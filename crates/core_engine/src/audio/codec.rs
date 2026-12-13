//! Thin wrappers over the Opus codec, fixed to the shape the session uses:
//! 48 kHz, one or two channels, 20 ms frames.

use rusty_opus::{Application, OpusDecoder, OpusEncoder};

use super::{AudioError, DEFAULT_BITRATE_BPS, MAX_PACKET_BYTES, SAMPLE_RATE, SAMPLES_PER_FRAME};

/// Encodes interleaved `f32` frames into Opus packets.
pub struct AudioEncoder {
    inner: OpusEncoder,
    channels: usize,
    scratch: Vec<u8>,
}

impl AudioEncoder {
    pub fn new(channels: usize) -> Result<Self, AudioError> {
        if !(1..=2).contains(&channels) {
            return Err(AudioError::Channels(channels));
        }
        let mut inner = OpusEncoder::new(SAMPLE_RATE as i32, channels, Application::Audio)?;
        inner.bitrate_bps = DEFAULT_BITRATE_BPS as i32;
        // Desktop audio is music and UI sounds more often than speech; a
        // complexity of 8 keeps a core mostly free for capture and encode of
        // video on the same machine.
        inner.complexity = 8;
        Ok(Self { inner, channels, scratch: vec![0u8; MAX_PACKET_BYTES] })
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    /// Encodes exactly one 20 ms frame of interleaved PCM.
    pub fn encode(&mut self, pcm: &[f32]) -> Result<&[u8], AudioError> {
        let want = SAMPLES_PER_FRAME * self.channels;
        if pcm.len() != want {
            return Err(AudioError::FrameSize { got: pcm.len(), want });
        }
        let n = self.inner.encode(pcm, SAMPLES_PER_FRAME, &mut self.scratch)?;
        Ok(&self.scratch[..n])
    }
}

/// Decodes Opus packets back to interleaved `f32` PCM, including concealment
/// for frames that never arrived.
pub struct AudioDecoder {
    inner: OpusDecoder,
    channels: usize,
}

impl AudioDecoder {
    pub fn new(channels: usize) -> Result<Self, AudioError> {
        if !(1..=2).contains(&channels) {
            return Err(AudioError::Channels(channels));
        }
        Ok(Self { inner: OpusDecoder::new(SAMPLE_RATE as i32, channels)?, channels })
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    /// Decodes one packet into `out`, which must hold one frame.
    pub fn decode(&mut self, packet: &[u8], out: &mut [f32]) -> Result<usize, AudioError> {
        let want = SAMPLES_PER_FRAME * self.channels;
        if out.len() < want {
            return Err(AudioError::FrameSize { got: out.len(), want });
        }
        Ok(self.inner.decode(packet, SAMPLES_PER_FRAME, out)?)
    }

    /// Packet-loss concealment: keeps the clock and the decoder's internal
    /// state continuous when a frame is missing.
    pub fn conceal(&mut self, out: &mut [f32]) -> Result<usize, AudioError> {
        self.decode(&[], out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::FRAME_US;

    fn tone(frames: usize, channels: usize) -> Vec<f32> {
        let mut pcm = Vec::with_capacity(frames * SAMPLES_PER_FRAME * channels);
        for f in 0..frames {
            for i in 0..SAMPLES_PER_FRAME {
                let t = ((f * SAMPLES_PER_FRAME + i) as f32) / SAMPLE_RATE as f32;
                let s = (2.0 * std::f32::consts::PI * 440.0 * t).sin() * 0.4;
                for _ in 0..channels {
                    pcm.push(s);
                }
            }
        }
        pcm
    }

    /// A round trip must preserve the signal's energy and keep every frame the
    /// same length, which is what the playout clock relies on.
    #[test]
    fn round_trip_preserves_a_tone() {
        let channels = 1;
        let frames = 50;
        let pcm = tone(frames, channels);
        let mut enc = AudioEncoder::new(channels).unwrap();
        let mut dec = AudioDecoder::new(channels).unwrap();
        let mut out = vec![0f32; SAMPLES_PER_FRAME];

        let mut energy_in = 0f64;
        let mut energy_out = 0f64;
        for f in 0..frames {
            let frame = &pcm[f * SAMPLES_PER_FRAME..(f + 1) * SAMPLES_PER_FRAME];
            let packet = enc.encode(frame).unwrap().to_vec();
            assert!(!packet.is_empty() && packet.len() <= MAX_PACKET_BYTES);
            let n = dec.decode(&packet, &mut out).unwrap();
            assert_eq!(n, SAMPLES_PER_FRAME);
            energy_in += frame.iter().map(|s| (s * s) as f64).sum::<f64>();
            energy_out += out.iter().map(|s| (s * s) as f64).sum::<f64>();
        }
        let ratio = energy_out / energy_in;
        assert!((0.5..2.0).contains(&ratio), "decoded energy ratio {ratio:.3} is not close to 1");
    }

    #[test]
    fn stereo_round_trips() {
        let channels = 2;
        let pcm = tone(4, channels);
        let mut enc = AudioEncoder::new(channels).unwrap();
        let mut dec = AudioDecoder::new(channels).unwrap();
        let mut out = vec![0f32; SAMPLES_PER_FRAME * channels];
        for f in 0..4 {
            let start = f * SAMPLES_PER_FRAME * channels;
            let frame = &pcm[start..start + SAMPLES_PER_FRAME * channels];
            let packet = enc.encode(frame).unwrap().to_vec();
            assert_eq!(dec.decode(&packet, &mut out).unwrap(), SAMPLES_PER_FRAME);
        }
    }

    #[test]
    fn misframed_input_is_rejected() {
        let mut enc = AudioEncoder::new(1).unwrap();
        assert!(matches!(enc.encode(&[0.0; 100]), Err(AudioError::FrameSize { .. })));
        assert!(matches!(AudioEncoder::new(3), Err(AudioError::Channels(3))));
    }

    /// Concealment must produce a full frame of finite samples.
    #[test]
    fn concealment_fills_a_frame() {
        let mut dec = AudioDecoder::new(1).unwrap();
        let mut out = vec![0f32; SAMPLES_PER_FRAME];
        assert_eq!(dec.conceal(&mut out).unwrap(), SAMPLES_PER_FRAME);
        assert!(out.iter().all(|s| s.is_finite()));
    }

    /// Reports the codec's cost per frame; the numbers are printed with
    /// `--nocapture` and recorded in the unit report.
    #[test]
    fn reports_encode_and_decode_cost() {
        let channels = 2;
        let frames = 500; // 10 s of audio
        let pcm = tone(frames, channels);
        let mut enc = AudioEncoder::new(channels).unwrap();
        let mut dec = AudioDecoder::new(channels).unwrap();
        let mut out = vec![0f32; SAMPLES_PER_FRAME * channels];
        let mut bytes = 0usize;

        let t0 = std::time::Instant::now();
        for f in 0..frames {
            let start = f * SAMPLES_PER_FRAME * channels;
            let frame = &pcm[start..start + SAMPLES_PER_FRAME * channels];
            let packet = enc.encode(frame).unwrap().to_vec();
            bytes += packet.len();
            dec.decode(&packet, &mut out).unwrap();
        }
        let elapsed = t0.elapsed();
        let audio_s = (frames as f64 * FRAME_US as f64) / 1_000_000.0;
        println!(
            "audio: {frames} frames ({audio_s:.1}s) encode+decode in {elapsed:?} = {:.1}x realtime, {:.0} kbps, {:.0} us/frame",
            audio_s / elapsed.as_secs_f64(),
            (bytes as f64 * 8.0) / audio_s / 1000.0,
            elapsed.as_micros() as f64 / frames as f64,
        );
        assert!(elapsed.as_secs_f64() < audio_s, "codec must run faster than realtime");
    }
}
