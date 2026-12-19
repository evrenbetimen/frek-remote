//! Capture -> delta -> encode pipeline on a dedicated OS thread.
//!
//! Capture APIs block (DXGI waits on the compositor), and encoding is CPU
//! bound, so neither runs on the async runtime. The thread paces itself to
//! the controller's FPS target and pushes encoded frames into a tiny bounded
//! queue; when the queue is full the frame is dropped and the next one is
//! forced to be a keyframe so the decoder never references a missing frame.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU32, AtomicU64, Ordering};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use remoti_proto::peer::VideoCodec;
use tokio::sync::mpsc;
use tracing::{info, warn};

use crate::audio::device::AudioChunks;
use crate::capture::{self, CaptureBackend, CaptureError, CaptureStatus};
use crate::encoder;
use crate::frame::{DeltaTracker, Frame};

/// Shared knobs between the session (async) and the pipeline thread.
pub struct StreamParams {
    pub bitrate_bps: AtomicU32,
    pub fps: AtomicU16,
    pub force_keyframe: AtomicBool,
    pub stop: AtomicBool,
    pub source_drops: AtomicU64,
    /// Downscale factor applied before encoding; 1 is native resolution.
    pub scale: AtomicU32,
    /// Native capture size, published by the pipeline so the session can weigh a
    /// budget against the pixels it would have to fill.
    pub native_width: AtomicU32,
    pub native_height: AtomicU32,
}

impl StreamParams {
    pub fn new(bitrate_bps: u32, fps: u16) -> Arc<Self> {
        Arc::new(Self {
            bitrate_bps: AtomicU32::new(bitrate_bps),
            fps: AtomicU16::new(fps.max(1)),
            force_keyframe: AtomicBool::new(true),
            stop: AtomicBool::new(false),
            source_drops: AtomicU64::new(0),
            scale: AtomicU32::new(1),
            native_width: AtomicU32::new(0),
            native_height: AtomicU32::new(0),
        })
    }

    pub fn request_keyframe(&self) {
        self.force_keyframe.store(true, Ordering::Relaxed);
    }
}

#[derive(Debug)]
pub enum StreamOutput {
    Config {
        codec: VideoCodec,
        width: u32,
        height: u32,
    },
    Frame {
        pts_us: u64,
        keyframe: bool,
        data: Vec<u8>,
        /// When the encoder finished, for the host's queue-wait measurement.
        ready_at: Instant,
    },
    Fatal(String),
}

pub const OUTPUT_QUEUE: usize = 2;

pub fn spawn(
    backend: CaptureBackend,
    codec: VideoCodec,
    params: Arc<StreamParams>,
    out: mpsc::Sender<StreamOutput>,
    audio: bool,
    display: Option<u32>,
) -> std::io::Result<(JoinHandle<()>, Option<AudioChunks>)> {
    // The capturer owns the audio stream, so the pipeline thread hands its
    // receiver back once capture is open.
    let (audio_tx, audio_rx) = std::sync::mpsc::sync_channel(1);
    let handle = std::thread::Builder::new().name("remoti-capture".into()).spawn(move || {
        if let Err(msg) = pipeline(backend, codec, &params, &out, audio, audio_tx, display) {
            warn!(error = %msg, "capture pipeline stopped");
            let _ = out.blocking_send(StreamOutput::Fatal(msg));
        }
    })?;
    Ok((handle, audio_rx.recv_timeout(std::time::Duration::from_secs(5)).ok().flatten()))
}

/// Box-filter downscale by an integer factor into `dst`. Averaging rather than
/// dropping pixels keeps anti-aliased text legible at half size, which is the
/// whole point of scaling instead of just sending fewer bytes.
fn downscale(src: &Frame, factor: u32, dst: &mut Frame) -> bool {
    let (w, h) = crate::quality::scaled_dims(src.width, src.height, factor);
    let f = factor as usize;
    let src_stride = src.stride();
    if src.data.len() < src_stride * src.height as usize || f < 2 {
        return false;
    }
    let out_stride = w as usize * 4;
    dst.width = w;
    dst.height = h;
    dst.data.resize(out_stride * h as usize, 0);
    dst.captured_at = src.captured_at;
    let samples = (f * f) as u32;
    for y in 0..h as usize {
        for x in 0..w as usize {
            let mut acc = [0u32; 4];
            for dy in 0..f {
                let row = (y * f + dy) * src_stride;
                for dx in 0..f {
                    let off = row + (x * f + dx) * 4;
                    let px = &src.data[off..off + 4];
                    acc[0] += u32::from(px[0]);
                    acc[1] += u32::from(px[1]);
                    acc[2] += u32::from(px[2]);
                    acc[3] += u32::from(px[3]);
                }
            }
            let d = y * out_stride + x * 4;
            for (c, sum) in acc.iter().enumerate() {
                dst.data[d + c] = (sum / samples) as u8;
            }
        }
    }
    true
}

fn pipeline(
    backend: CaptureBackend,
    codec: VideoCodec,
    params: &StreamParams,
    out: &mpsc::Sender<StreamOutput>,
    audio: bool,
    audio_tx: std::sync::mpsc::SyncSender<Option<AudioChunks>>,
    display: Option<u32>,
) -> Result<(), String> {
    let mut capturer = capture::open_display(backend, audio, display).map_err(|e| e.to_string())?;
    let _ = audio_tx.send(capturer.take_audio());
    let mut encoder =
        encoder::create(codec, params.bitrate_bps.load(Ordering::Relaxed), params.fps.load(Ordering::Relaxed))
            .map_err(|e| e.to_string())?;
    let mut frame = Frame::new();
    let mut scaled = Frame::new();
    let mut tracker = DeltaTracker::new();
    let started = Instant::now();
    let mut have_frame = false;
    // Deadline pacing: each frame owns a slot in time and the work happens
    // inside it. Sleeping the whole interval *after* encoding makes the period
    // interval + work, which is how a 30 fps target produced 23.
    let mut next_due = Instant::now();
    let mut window = (Instant::now(), 0u32, 0u32, 0u64, 0u64);
    let (w, h) = capturer.size();
    info!(width = w, height = h, "capture started");

    while !params.stop.load(Ordering::Relaxed) {
        let fps = params.fps.load(Ordering::Relaxed).max(1);
        let interval = Duration::from_secs(1) / u32::from(fps);

        // Frame-rate cap: never encode faster than the controller allows, but
        // charge the work against the interval instead of adding to it.
        let now = Instant::now();
        if next_due > now {
            std::thread::sleep(next_due - now);
            window.3 += 1;
        }
        next_due += interval;
        let after_wait = Instant::now();
        if next_due < after_wait {
            // Fell behind (slow encode, stalled grab): take the next slot from
            // now rather than bursting to catch up.
            next_due = after_wait;
        }

        let status = match capturer.capture(interval.min(Duration::from_millis(100)), &mut frame) {
            Ok(s) => s,
            Err(CaptureError::AccessLost) => {
                // Desktop switch / resolution change: rebuild the capturer.
                warn!("capture access lost; reopening");
                std::thread::sleep(Duration::from_millis(200));
                capturer = capture::open_display(backend, audio, display).map_err(|e| e.to_string())?;
                tracker.reset();
                params.request_keyframe();
                continue;
            }
            Err(e) => return Err(e.to_string()),
        };

        params.native_width.store(frame.width, Ordering::Relaxed);
        params.native_height.store(frame.height, Ordering::Relaxed);

        // Downscale before anything looks at the pixels: the delta tracker, the
        // encoder and the size the viewer is told to expect all follow this.
        let factor = params.scale.load(Ordering::Relaxed).max(1);
        let view: &Frame = if factor > 1 && downscale(&frame, factor, &mut scaled) { &scaled } else { &frame };

        let force = params.force_keyframe.load(Ordering::Relaxed);
        match status {
            CaptureStatus::Unchanged if !(force && have_frame) => continue,
            CaptureStatus::Unchanged => {}
            CaptureStatus::Updated { dirty } => {
                have_frame = true;
                let delta = tracker.update(view, dirty.as_deref());
                if delta.resized {
                    // A new size is a new stream for the decoder: restart the
                    // encoder too, since its session is bound to the old one.
                    encoder = encoder::create(codec, params.bitrate_bps.load(Ordering::Relaxed), fps)
                        .map_err(|e| e.to_string())?;
                    let cfg = StreamOutput::Config { codec: encoder.codec(), width: view.width, height: view.height };
                    if out.blocking_send(cfg).is_err() {
                        return Ok(());
                    }
                    params.request_keyframe();
                } else if delta.is_empty() && !force {
                    continue;
                }
            }
        }

        let force = params.force_keyframe.swap(false, Ordering::Relaxed);
        encoder.set_rate(params.bitrate_bps.load(Ordering::Relaxed), fps);
        let pts = started.elapsed();
        let encode_started = Instant::now();
        let encoded = match encoder.encode(view, pts, force) {
            Ok(Some(e)) => e,
            Ok(None) => {
                if force {
                    params.request_keyframe();
                }
                continue;
            }
            Err(e) if encoder.is_hardware() => {
                // GPU reset, driver update, session limit: continue in software
                // with the same codec so the viewer's decoder stays valid.
                warn!(error = %e, backend = encoder.backend(), "hardware encoder failed; switching to software");
                encoder = encoder::create_software(codec, params.bitrate_bps.load(Ordering::Relaxed), fps)
                    .map_err(|se| format!("{e}; no software fallback: {se}"))?;
                params.request_keyframe();
                continue;
            }
            Err(e) => return Err(e.to_string()),
        };
        window.1 += 1;
        window.2 += encode_started.elapsed().as_millis() as u32;
        window.4 += encoded.data.len() as u64;
        if window.0.elapsed() >= Duration::from_secs(1) {
            let secs = window.0.elapsed().as_secs_f64();
            info!(
                frames = window.1,
                fps = (f64::from(window.1) / secs).round() as u32,
                encode_ms = window.2 as f64 / f64::from(window.1.max(1)),
                paced = window.3,
                kbps = (window.4 as f64 * 8.0) / secs / 1000.0,
                "capture producing"
            );
            window = (Instant::now(), 0, 0, 0, 0);
        }
        let msg = StreamOutput::Frame {
            pts_us: pts.as_micros().min(u128::from(u64::MAX)) as u64,
            keyframe: encoded.keyframe,
            data: encoded.data,
            ready_at: Instant::now(),
        };
        match out.try_send(msg) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Full(_)) => {
                params.source_drops.fetch_add(1, Ordering::Relaxed);
                params.request_keyframe();
            }
            Err(mpsc::error::TrySendError::Closed(_)) => return Ok(()),
        }
    }
    Ok(())
}
