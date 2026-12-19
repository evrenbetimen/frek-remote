//! What the screen grab alone costs, with no encoder and no link in the way.
//!
//! The pipeline reports the rate it produces, but that number hides where the
//! time goes: a slow grab, a slow encoder and a slow socket all look the same
//! from the outside. This measures only the grab, frame by frame, so the answer
//! is a distribution rather than a suspicion.
//!
//! ```text
//! cargo run -p remoti-core --example capture_bench -- --frames 300
//! ```

use std::time::{Duration, Instant};

use remoti_core::capture::{self, CaptureBackend, CaptureStatus};
use remoti_core::frame::Frame;

fn main() -> anyhow::Result<()> {
    let mut backend = CaptureBackend::Auto;
    let mut frames = 300usize;
    let mut timeout_ms = 100u64;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut iter = args.iter();
    while let Some(flag) = iter.next() {
        match flag.as_str() {
            "--backend" => {
                backend = match iter.next().map(String::as_str) {
                    Some("synthetic") => CaptureBackend::Synthetic,
                    _ => CaptureBackend::Auto,
                }
            }
            "--frames" => frames = iter.next().and_then(|v| v.parse().ok()).unwrap_or(300),
            "--timeout-ms" => timeout_ms = iter.next().and_then(|v| v.parse().ok()).unwrap_or(100),
            other => anyhow::bail!("unknown argument {other}"),
        }
    }

    let mut capturer = capture::open(backend)?;
    let (w, h) = capturer.size();
    let mut frame = Frame::new();
    let mut samples = Vec::with_capacity(frames);
    let mut updated = 0usize;
    let mut unchanged = 0usize;
    let timeout = Duration::from_millis(timeout_ms);
    let started = Instant::now();

    for _ in 0..frames {
        let at = Instant::now();
        match capturer.capture(timeout, &mut frame)? {
            CaptureStatus::Updated { .. } => updated += 1,
            CaptureStatus::Unchanged => unchanged += 1,
        }
        samples.push(at.elapsed().as_secs_f64() * 1000.0);
    }

    let wall = started.elapsed().as_secs_f64();
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p = |q: f64| samples[((samples.len() as f64 - 1.0) * q) as usize];
    let mean: f64 = samples.iter().sum::<f64>() / samples.len() as f64;
    println!(
        "{w}x{h} backend={backend:?} frames={frames} updated={updated} unchanged={unchanged} \
         grab_ms mean={mean:.1} p50={:.1} p95={:.1} max={:.1} | achievable fps (mean) {:.1} (p50) {:.1}",
        p(0.5),
        p(0.95),
        samples[samples.len() - 1],
        1000.0 / mean,
        1000.0 / p(0.5),
    );
    println!("wall {:.2}s over {frames} grabs = {:.1} grabs/s", wall, frames as f64 / wall);
    Ok(())
}
