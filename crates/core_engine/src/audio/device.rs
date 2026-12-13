//! Audio devices: the only part of the audio path that touches hardware.
//!
//! Everything here is gated to the desktop targets. Linux builds the agent
//! without a device backend, which keeps CI free of ALSA while the codec,
//! resampling and playout logic stay fully testable.

use std::sync::mpsc as std_mpsc;

use super::AudioError;

/// Why audio is unavailable. Every variant is reportable to the user rather
/// than fatal: a session without audio is still a working session.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum DeviceError {
    #[error("no audio output device")]
    NoOutputDevice,
    #[error("no audio input device")]
    NoInputDevice,
    #[error("audio capture needs permission: {0}")]
    Permission(&'static str),
    #[error("audio device error: {0}")]
    Os(String),
    #[error("audio capture is not implemented on this platform")]
    Unsupported,
}

/// Messages from the capture side. `Closed` means capture stopped for a reason
/// already reported.
pub type AudioChunks = std_mpsc::Receiver<Result<Vec<f32>, DeviceError>>;

/// System audio capture for the host.
///
/// macOS attaches to the ScreenCaptureKit stream the video path already runs,
/// because that is the only way to capture system audio without a virtual
/// device and it shares the one Screen Recording permission the app asks for.
pub fn system_audio(channels: usize) -> Result<AudioChunks, DeviceError> {
    platform::system_audio(channels)
}

/// Playback for the viewer.
pub fn playback(channels: usize) -> Result<Playback, DeviceError> {
    platform::playback(channels)
}

/// True when this build can capture or play at all, for the UI to render an
/// honest state instead of offering a toggle that cannot work.
pub fn supported() -> bool {
    cfg!(any(target_os = "macos", target_os = "windows"))
}

/// Writes interleaved 48 kHz frames to the default output device.
pub struct Playback {
    channels: usize,
    sink: platform::Sink,
}

impl Playback {
    pub fn channels(&self) -> usize {
        self.channels
    }

    /// Queues one frame. Never blocks: if the device side is behind, the frame
    /// is dropped, which is the correct failure for realtime audio.
    pub fn write(&self, pcm: &[f32]) -> Result<(), DeviceError> {
        self.sink.write(pcm)
    }
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
mod platform {
    use super::{AudioChunks, DeviceError, Playback};
    use std::collections::VecDeque;
    use std::sync::{Arc, Mutex};

    /// Shared between the caller and the device callback.
    pub struct Sink {
        pending: Arc<Mutex<VecDeque<f32>>>,
        cap: usize,
        _stream: cpal::Stream,
    }

    impl Sink {
        pub fn write(&self, pcm: &[f32]) -> Result<(), DeviceError> {
            let mut q = self.pending.lock().map_err(|_| DeviceError::Os("audio queue poisoned".into()))?;
            // Keep only the newest audio: stale samples are worse than silence.
            while q.len() + pcm.len() > self.cap {
                q.pop_front();
            }
            q.extend(pcm.iter().copied());
            Ok(())
        }
    }

    pub fn playback(channels: usize) -> Result<Playback, DeviceError> {
        use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};

        let host = cpal::default_host();
        let device = host.default_output_device().ok_or(DeviceError::NoOutputDevice)?;
        let config = cpal::StreamConfig {
            channels: channels as u16,
            sample_rate: super::super::SAMPLE_RATE as cpal::SampleRate,
            buffer_size: cpal::BufferSize::Default,
        };
        // 200 ms of slack at 48 kHz; the jitter buffer owns real latency policy.
        let cap = 48_000 / 5 * channels;
        let pending: Arc<Mutex<VecDeque<f32>>> = Arc::new(Mutex::new(VecDeque::with_capacity(cap)));
        let cb_queue = pending.clone();
        let stream = device
            .build_output_stream::<f32, _, _>(
                config,
                move |out: &mut [f32], _: &cpal::OutputCallbackInfo| {
                    let mut q = match cb_queue.lock() {
                        Ok(q) => q,
                        Err(_) => {
                            out.fill(0.0);
                            return;
                        }
                    };
                    for sample in out.iter_mut() {
                        *sample = q.pop_front().unwrap_or(0.0);
                    }
                },
                move |err| tracing::warn!(error = %err, "audio output error"),
                None,
            )
            .map_err(|e| DeviceError::Os(e.to_string()))?;
        stream.play().map_err(|e| DeviceError::Os(e.to_string()))?;
        Ok(Playback { channels, sink: Sink { pending, cap, _stream: stream } })
    }

    /// Audio capture is attached to the ScreenCaptureKit stream, not opened
    /// here; see `capture::sck`.
    pub fn system_audio(_channels: usize) -> Result<AudioChunks, DeviceError> {
        Err(DeviceError::Unsupported)
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
mod platform {
    use super::{AudioChunks, DeviceError, Playback};

    pub struct Sink;

    impl Sink {
        pub fn write(&self, _pcm: &[f32]) -> Result<(), DeviceError> {
            Err(DeviceError::Unsupported)
        }
    }

    pub fn playback(_channels: usize) -> Result<Playback, DeviceError> {
        Err(DeviceError::Unsupported)
    }

    pub fn system_audio(_channels: usize) -> Result<AudioChunks, DeviceError> {
        Err(DeviceError::Unsupported)
    }
}

/// Marker so `AudioError` stays reachable from this module's callers without a
/// second error type leaking into the pipeline.
pub fn codec_error(e: AudioError) -> DeviceError {
    DeviceError::Os(e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Reporting support must match the build, so the UI can trust it.
    #[test]
    fn supported_matches_the_target() {
        let expected = cfg!(any(target_os = "macos", target_os = "windows"));
        assert_eq!(supported(), expected);
    }

    /// Opening the real output device is a manual check: CI runners have no
    /// sound card, so this is ignored unless asked for with `--ignored`.
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    #[ignore = "needs a real audio output device"]
    fn plays_a_frame_to_the_default_device() {
        use super::super::{SAMPLE_RATE, SAMPLES_PER_FRAME};
        let playback = playback(2).expect("default output device");
        let tone: Vec<f32> = (0..SAMPLES_PER_FRAME)
            .flat_map(|i| {
                let t = i as f32 / SAMPLE_RATE as f32;
                let s = (2.0 * std::f32::consts::PI * 440.0 * t).sin() * 0.2;
                [s, s]
            })
            .collect();
        for _ in 0..25 {
            playback.write(&tone).expect("queue a frame");
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        println!("played {} ms to the default device", 25 * 20);
    }

    /// On a platform without a backend every entry point reports cleanly rather
    /// than panicking, which is what the agent's failure path relies on.
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    #[test]
    fn unavailable_backend_reports_instead_of_panicking() {
        assert!(matches!(playback(2), Err(DeviceError::Unsupported)));
        assert!(matches!(system_audio(2), Err(DeviceError::Unsupported)));
    }
}
