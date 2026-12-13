//! Audio: Opus at 48 kHz in 20 ms frames, stamped on the same clock as video
//! so the viewer can align playback with the picture.
//!
//! Nothing here touches an audio device, which keeps the codec, resampling and
//! playout logic testable on any machine, including CI runners with no sound
//! hardware. Device capture and playback live behind [`crate::audio::device`].

pub mod codec;
pub mod device;
pub mod jitter;
pub mod pipeline;
pub mod resample;

/// Opus's native rate. Every capture path converts to this before encoding.
pub const SAMPLE_RATE: u32 = 48_000;

/// Frame duration. 20 ms is the Opus default and keeps latency and overhead
/// balanced for interactive use.
pub const FRAME_MS: u32 = 20;

/// Samples per channel in one frame.
pub const SAMPLES_PER_FRAME: usize = (SAMPLE_RATE as usize * FRAME_MS as usize) / 1000;

/// Frame duration in microseconds, for stamping and playout scheduling.
pub const FRAME_US: u64 = FRAME_MS as u64 * 1000;

/// 64 kbit/s mono or stereo is transparent enough for desktop audio and fits
/// comfortably beside a video stream.
pub const DEFAULT_BITRATE_BPS: u32 = 64_000;

/// Desktop audio is captured and played as stereo.
pub const AUDIO_CHANNELS: usize = 2;

/// Upper bound on a single encoded frame; Opus never exceeds this at 48 kHz.
pub const MAX_PACKET_BYTES: usize = 1_500;

pub use codec::{AudioDecoder, AudioEncoder};
pub use device::{DeviceError, Playback};
pub use jitter::{JitterBuffer, Playout};
pub use pipeline::{Packetizer, Player};
pub use resample::Resampler;

#[derive(Debug, thiserror::Error)]
pub enum AudioError {
    #[error("opus: {0}")]
    Opus(String),
    #[error("unsupported channel count {0}; mono or stereo only")]
    Channels(usize),
    #[error("pcm buffer holds {got} samples, expected a multiple of {want}")]
    FrameSize { got: usize, want: usize },
}

impl From<rusty_opus::Error> for AudioError {
    fn from(e: rusty_opus::Error) -> Self {
        AudioError::Opus(format!("{e:?}"))
    }
}
