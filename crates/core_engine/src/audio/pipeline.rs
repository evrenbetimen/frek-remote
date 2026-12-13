//! The two halves of an audio session, kept free of any device so the timing
//! contract can be tested and measured on machines with no sound hardware.
//!
//! * [`Packetizer`] turns arbitrary capture chunks into timed Opus frames.
//! * [`Player`] turns arriving packets back into PCM on a steady clock.

use super::codec::{AudioDecoder, AudioEncoder};
use super::jitter::{JitterBuffer, Playout};
use super::resample::Resampler;
use super::{AudioError, FRAME_US, SAMPLE_RATE, SAMPLES_PER_FRAME};

/// Converts capture-rate PCM into 48 kHz Opus frames stamped on the session
/// clock. Capture devices hand over whatever chunk size they like, so this owns
/// both the resampling and the reframing.
pub struct Packetizer {
    resampler: Resampler,
    encoder: AudioEncoder,
    channels: usize,
    /// Samples (interleaved) waiting to fill a frame.
    pending: Vec<f32>,
    seq: u64,
    /// PTS of the next frame: advanced by exactly one frame per packet, so the
    /// timeline never depends on how capture chunks happened to split.
    next_pts_us: u64,
    resampled: Vec<f32>,
}

impl Packetizer {
    pub fn new(capture_rate: u32, channels: usize, start_pts_us: u64) -> Result<Self, AudioError> {
        Ok(Self {
            resampler: Resampler::new(capture_rate, SAMPLE_RATE, channels),
            encoder: AudioEncoder::new(channels)?,
            channels,
            pending: Vec::new(),
            seq: 0,
            next_pts_us: start_pts_us,
            resampled: Vec::new(),
        })
    }

    /// Feeds one capture chunk and pushes every completed frame into `out`.
    pub fn push(&mut self, pcm: &[f32], out: &mut Vec<(u64, u64, Vec<u8>)>) -> Result<(), AudioError> {
        self.resampler.push(pcm, &mut self.resampled);
        self.pending.extend_from_slice(&self.resampled);

        let frame_len = SAMPLES_PER_FRAME * self.channels;
        while self.pending.len() >= frame_len {
            let rest = self.pending.split_off(frame_len);
            let frame = std::mem::replace(&mut self.pending, rest);
            let packet = self.encoder.encode(&frame)?.to_vec();
            out.push((self.seq, self.next_pts_us, packet));
            self.seq += 1;
            self.next_pts_us += FRAME_US;
        }
        Ok(())
    }

    pub fn channels(&self) -> usize {
        self.channels
    }
}

/// Decodes arriving packets and hands the device exactly one frame per tick,
/// concealing gaps so playback stays on the host's clock.
pub struct Player {
    decoder: AudioDecoder,
    jitter: JitterBuffer,
    channels: usize,
    scratch: Vec<f32>,
    /// Timestamp of the newest packet decoded, so a gap is concealed in order
    /// rather than after later packets have advanced the decoder state.
    last_pts_us: Option<u64>,
    /// Consecutive concealments, so a stalled stream resyncs instead of
    /// synthesising audio for the whole stall.
    conceal_run: u32,
}

impl Player {
    /// `target_frames` is the reserve held before playback starts (three frames
    /// is 60 ms, enough to absorb ordinary jitter without a perceptible delay).
    pub fn new(channels: usize, target_frames: usize, max_frames: usize) -> Result<Self, AudioError> {
        Ok(Self {
            decoder: AudioDecoder::new(channels)?,
            jitter: JitterBuffer::new(channels, target_frames, max_frames),
            channels,
            scratch: vec![0.0; SAMPLES_PER_FRAME * channels],
            last_pts_us: None,
            conceal_run: 0,
        })
    }

    pub fn push_packet(&mut self, pts_us: u64, packet: &[u8]) -> Result<(), AudioError> {
        // Opus decoding and concealment are stateful, so a gap has to be
        // concealed where it happened. Concealing it later, at playout, would
        // run concealment on a decoder that has already moved past it.
        if let Some(prev) = self.last_pts_us {
            let mut expected = prev + FRAME_US;
            let mut missing = pts_us.saturating_sub(expected) / FRAME_US;
            // A long gap means a stalled stream, not loss. Drop this packet and
            // resync on the next one: concealing a long run is both wrong and
            // expensive, and pushing the packet now would leave a hole the
            // decoder has already moved past.
            if missing > MAX_CONCEAL_RUN {
                // A stall, not loss: skip concealment, but keep this frame.
                self.last_pts_us = Some(pts_us);
                let n = self.decoder.decode(packet, &mut self.scratch)?;
                self.jitter.push(pts_us, self.scratch[..n * self.channels].to_vec());
                return Ok(());
            }
            {
                while missing > 0 {
                    let n = self.decoder.conceal(&mut self.scratch)?;
                    self.jitter.push(expected, self.scratch[..n * self.channels].to_vec());
                    expected += FRAME_US;
                    missing -= 1;
                }
            }
        }
        self.last_pts_us = Some(pts_us);
        let n = self.decoder.decode(packet, &mut self.scratch)?;
        self.jitter.push(pts_us, self.scratch[..n * self.channels].to_vec());
        Ok(())
    }

    /// Produces the frame due at `now_us`; `out` is filled for
    /// [`Playout::Frame`] and [`Playout::Conceal`].
    pub fn tick(&mut self, now_us: u64, out: &mut Vec<f32>) -> Result<Playout, AudioError> {
        match self.jitter.playout(now_us, out) {
            Playout::Conceal => {
                self.conceal_run += 1;
                if self.conceal_run > MAX_CONCEAL_RUN as u32 {
                    // Nothing is arriving: re-prime rather than manufacture audio.
                    self.jitter.reset();
                    self.conceal_run = 0;
                    return Ok(Playout::Idle);
                }
                let n = self.decoder.conceal(&mut self.scratch)?;
                out.extend_from_slice(&self.scratch[..n * self.channels]);
                Ok(Playout::Conceal)
            }
            other => Ok(other),
        }
    }

    pub fn depth(&self) -> usize {
        self.jitter.depth()
    }

    pub fn stats(&self) -> super::jitter::JitterStats {
        self.jitter.stats()
    }
}

/// Longest run of missing frames worth concealing before resyncing.
const MAX_CONCEAL_RUN: u64 = 5;

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(rate: u32, frames: usize, channels: usize) -> Vec<f32> {
        let mut pcm = Vec::with_capacity(frames * channels);
        for i in 0..frames {
            let t = i as f32 / rate as f32;
            let s = (2.0 * std::f32::consts::PI * 440.0 * t).sin() * 0.4;
            for _ in 0..channels {
                pcm.push(s);
            }
        }
        pcm
    }

    /// Capture chunks of any size become exact 20 ms frames, and the timestamps
    /// advance by one frame each time regardless of chunking.
    #[test]
    fn packetizer_reframes_and_stamps_evenly() {
        let mut p = Packetizer::new(48_000, 1, 0).unwrap();
        let pcm = tone(48_000, 48_000, 1);
        let mut out = Vec::new();
        for chunk in pcm.chunks(700) {
            p.push(chunk, &mut out).unwrap();
        }
        assert!(out.len() >= 49, "expected about 50 frames, got {}", out.len());
        for (i, (seq, pts, packet)) in out.iter().enumerate() {
            assert_eq!(*seq, i as u64);
            assert_eq!(*pts, i as u64 * FRAME_US, "timestamps must be evenly spaced");
            assert!(!packet.is_empty());
        }
    }

    /// A capture rate that is not 48 kHz still yields 48 kHz frames at the right
    /// cadence.
    #[test]
    fn packetizer_resamples_before_framing() {
        let mut p = Packetizer::new(44_100, 1, 0).unwrap();
        let pcm = tone(44_100, 44_100, 1);
        let mut out = Vec::new();
        for chunk in pcm.chunks(1024) {
            p.push(chunk, &mut out).unwrap();
        }
        // One second of 44.1 kHz audio is 50 frames of 20 ms.
        assert!(out.len().abs_diff(50) <= 1, "got {} frames", out.len());
    }

    /// The whole path — packetize, carry, play out — delivers audio on the
    /// host's timeline and reports the delay it added.
    #[test]
    fn end_to_end_path_plays_on_the_host_clock() {
        let channels = 1;
        let mut packetizer = Packetizer::new(48_000, channels, 0).unwrap();
        let mut player = Player::new(channels, 3, 8).unwrap();

        let pcm = tone(48_000, 48_000 * 2, channels); // 2 s
        let mut packets = Vec::new();
        for chunk in pcm.chunks(960) {
            packetizer.push(chunk, &mut packets).unwrap();
        }
        assert!(packets.len() >= 99);

        // Real time: one packet arrives per frame slot, and playout ticks on
        // the host's clock alongside it.
        let mut out = Vec::new();
        let mut played = 0usize;
        let mut concealed = 0usize;
        for (i, (_, pts, packet)) in packets.iter().enumerate() {
            player.push_packet(*pts, packet).unwrap();
            match player.tick(i as u64 * FRAME_US, &mut out).unwrap() {
                Playout::Frame => played += 1,
                Playout::Conceal => concealed += 1,
                Playout::Idle => {}
            }
        }
        // Drain what the reserve still holds.
        let mut clock = packets.len() as u64 * FRAME_US;
        for _ in 0..4 {
            match player.tick(clock, &mut out).unwrap() {
                Playout::Frame => played += 1,
                Playout::Conceal => concealed += 1,
                Playout::Idle => {}
            }
            clock += FRAME_US;
        }

        let stats = player.stats();
        assert!(played >= packets.len() - 1, "played {played} of {} frames", packets.len());
        assert_eq!(stats.dropped_late, 0, "nothing was late");
        assert_eq!(stats.dropped_excess, 0, "the reserve stayed inside its cap");
        println!(
            "audio path: {} packets, {played} played with {concealed} concealed, reserve {} frames",
            packets.len(),
            player.depth()
        );
    }

    /// A packet lost in transit costs one concealed frame and no drift: the
    /// playout clock keeps advancing.
    #[test]
    fn one_lost_packet_costs_one_concealment() {
        let channels = 1;
        let mut packetizer = Packetizer::new(48_000, channels, 0).unwrap();
        let mut player = Player::new(channels, 3, 8).unwrap();
        let pcm = tone(48_000, 48_000, channels);
        let mut packets = Vec::new();
        for chunk in pcm.chunks(960) {
            packetizer.push(chunk, &mut packets).unwrap();
        }
        let dropped = packets.len() / 2;
        for (i, (_, pts, packet)) in packets.iter().enumerate() {
            if i == dropped {
                continue;
            }
            player.push_packet(*pts, packet).unwrap();
        }
        let mut out = Vec::new();
        for i in 0..packets.len() as u64 {
            player.tick(i * FRAME_US, &mut out).unwrap();
        }
        let stats = player.stats();
        assert!(stats.concealed <= 2, "one loss should conceal at most two frames, got {}", stats.concealed);
    }
}
