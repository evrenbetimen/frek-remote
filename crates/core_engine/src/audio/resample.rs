//! Streaming sample-rate conversion to the codec's 48 kHz.
//!
//! Capture devices hand back whatever rate their hardware is set to (44.1 kHz
//! is common for microphones, 48 kHz for loopback). Everything is converted
//! once, on the host, so the wire carries exactly one format.

/// Linear-interpolating converter for interleaved PCM.
///
/// Linear interpolation is deliberate: the intervening rate is close to the
/// target in every case that reaches here (44.1 -> 48 and 48 -> 48), the error
/// sits well below the Opus noise floor, and it costs a few multiply-adds per
/// sample on the capture thread. The fractional position is carried across
/// `push` calls so chunk boundaries add no clicks.
pub struct Resampler {
    channels: usize,
    /// Input samples advanced per output sample.
    step: f64,
    /// Fractional position between the previous and current input frame.
    pos: f64,
    /// Last input frame of the previous chunk, per channel.
    prev: Vec<f32>,
    started: bool,
}

impl Resampler {
    /// `from` and `to` are sample rates in Hz; `channels` is 1 or 2.
    pub fn new(from: u32, to: u32, channels: usize) -> Self {
        assert!(channels >= 1, "at least one channel");
        let step = if to == 0 { 1.0 } else { from as f64 / to as f64 };
        Self { channels, step, pos: 0.0, prev: vec![0.0; channels], started: false }
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    /// True when input passes through unchanged.
    pub fn is_identity(&self) -> bool {
        self.step == 1.0
    }

    /// Converts one chunk of interleaved input, appending to `out`.
    ///
    /// `out` is cleared first, so callers can reuse a buffer across chunks.
    pub fn push(&mut self, input: &[f32], out: &mut Vec<f32>) {
        out.clear();
        let ch = self.channels;
        let frames_in = input.len() / ch;
        if frames_in == 0 {
            return;
        }

        if self.is_identity() {
            out.extend_from_slice(&input[..frames_in * ch]);
            self.prev.copy_from_slice(&input[(frames_in - 1) * ch..frames_in * ch]);
            self.started = true;
            return;
        }

        // Interpolation needs the previous chunk's last frame, otherwise every
        // chunk boundary steps over the interval between the two and the output
        // runs short by one frame per chunk.
        let mut carried = Vec::new();
        let work: &[f32] = if self.started {
            carried.reserve(input.len() + ch);
            carried.extend_from_slice(&self.prev);
            carried.extend_from_slice(input);
            &carried
        } else {
            input
        };

        let frames = work.len() / ch;
        if !self.started {
            self.prev.copy_from_slice(&work[..ch]);
            self.started = true;
            self.pos = 0.0;
        }

        loop {
            let base = self.pos.floor() as usize;
            let frac = (self.pos - base as f64) as f32;
            if base + 1 >= frames {
                break;
            }
            for c in 0..ch {
                let s0 = work[base * ch + c];
                let s1 = work[(base + 1) * ch + c];
                out.push(s0 + (s1 - s0) * frac);
            }
            self.pos += self.step;
        }

        // The next chunk starts at this chunk's last frame, so carry the phase
        // relative to that frame.
        self.pos -= (frames - 1) as f64;
        if self.pos < 0.0 {
            self.pos = 0.0;
        }
        let last = &work[(frames - 1) * ch..frames * ch];
        self.prev.copy_from_slice(last);
    }

    /// Number of output frames `push` will emit for `input_frames` input
    /// frames, used by tests and by callers sizing buffers.
    pub fn output_frames(&self, input_frames: usize) -> usize {
        if self.is_identity() || input_frames == 0 {
            return input_frames;
        }
        ((input_frames as f64 - self.pos) / self.step).ceil().max(0.0) as usize
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sine(rate: u32, hz: f64, frames: usize) -> Vec<f32> {
        (0..frames).map(|i| (2.0 * std::f64::consts::PI * hz * i as f64 / rate as f64).sin() as f32).collect()
    }

    #[test]
    fn identity_passes_samples_through() {
        let mut r = Resampler::new(48_000, 48_000, 1);
        assert!(r.is_identity());
        let input = sine(48_000, 440.0, 480);
        let mut out = Vec::new();
        r.push(&input, &mut out);
        assert_eq!(out, input);
    }

    /// 1 s of audio at 44.1 kHz becomes 1 s at 48 kHz, within the chunking
    /// rounding of a single frame.
    #[test]
    fn converts_44100_to_48000_in_one_second() {
        let mut r = Resampler::new(44_100, 48_000, 1);
        let input = sine(44_100, 440.0, 44_100);
        let mut out = Vec::new();
        r.push(&input, &mut out);
        let expected = 48_000;
        let tolerance = 48; // one millisecond
        assert!(
            out.len().abs_diff(expected) <= tolerance,
            "got {} output frames, expected about {expected}",
            out.len()
        );
    }

    /// Chunked conversion must produce the same length as one big chunk: the
    /// phase has to survive the boundary.
    #[test]
    fn chunking_does_not_accumulate_drift() {
        let input = sine(44_100, 440.0, 44_100);
        let mut whole = Resampler::new(44_100, 48_000, 1);
        let mut a = Vec::new();
        whole.push(&input, &mut a);

        let mut split = Resampler::new(44_100, 48_000, 1);
        let mut b = Vec::new();
        let mut chunk = Vec::new();
        for part in input.chunks(441) {
            split.push(part, &mut chunk);
            b.extend_from_slice(&chunk);
        }
        assert!(a.len().abs_diff(b.len()) <= 8, "chunked output {} vs single-chunk {}", b.len(), a.len());
    }

    #[test]
    fn stereo_stays_interleaved() {
        let mut r = Resampler::new(44_100, 48_000, 2);
        let mut input = Vec::new();
        for i in 0..441 {
            input.push(i as f32);
            input.push(-(i as f32));
        }
        let mut out = Vec::new();
        r.push(&input, &mut out);
        assert_eq!(out.len() % 2, 0);
        for pair in out.chunks(2) {
            assert!((pair[0] + pair[1]).abs() < 1.0, "channels must stay paired: {pair:?}");
        }
    }

    #[test]
    fn upsampling_preserves_a_tone() {
        let mut r = Resampler::new(24_000, 48_000, 1);
        let input = sine(24_000, 440.0, 24_000);
        let mut out = Vec::new();
        r.push(&input, &mut out);
        assert!(out.len().abs_diff(48_000) <= 48, "got {}", out.len());
        // Zero crossings per second stay at 2 * 440 for a 440 Hz tone.
        let crossings = out.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
        assert!((crossings as i64 - 440).abs() <= 2, "tone drifted: {crossings} crossings");
    }
}
