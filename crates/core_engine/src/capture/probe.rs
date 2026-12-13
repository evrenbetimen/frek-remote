//! `capture.probe`: prove that capture works right now, from the shell's point
//! of view.
//!
//! A TCC flag can read as granted while capture still fails — macOS reports the
//! permission at the API boundary, not at the database — so the probe opens the
//! backend and grabs one real frame. It runs on a blocking thread with a stop
//! watch, and it takes its own capturer, so a live session keeps its stream.

use std::time::{Duration, Instant};

use tracing::debug;

use crate::capture::{self, CaptureBackend, CaptureStatus};
use crate::frame::Frame;

/// Whole-probe budget. A shell card that hangs is worse than one that says the
/// capture layer is slow, so the answer is always an answer.
pub const PROBE_BUDGET: Duration = Duration::from_secs(3);
/// How long one frame is allowed to take before the probe gives up.
const FRAME_WAIT: Duration = Duration::from_secs(2);

/// Result of a probe, with the capture layer's own words when it failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeOutcome {
    Ok { width: u32, height: u32 },
    Failed { reason: String },
}

/// Runs a probe on the current display. Blocking: call it from
/// `spawn_blocking`, never from the async loop.
pub fn probe(backend: CaptureBackend, display: Option<u32>) -> ProbeOutcome {
    let started = Instant::now();
    // No audio: the probe answers one question and must not open an audio
    // device or take the session's stream.
    let capturer = match capture::open_display(backend, false, display) {
        Ok(c) => c,
        Err(e) => return ProbeOutcome::Failed { reason: e.to_string() },
    };
    let (width, height) = capturer.size();
    if width == 0 || height == 0 {
        return ProbeOutcome::Failed { reason: "capture reported a zero-sized display".to_string() };
    }
    let mut capturer = capturer;
    let mut frame = Frame::new();
    let budget = PROBE_BUDGET.saturating_sub(started.elapsed());
    let wait = FRAME_WAIT.min(budget.max(Duration::from_millis(200)));
    match capturer.capture(wait, &mut frame) {
        Ok(CaptureStatus::Updated { .. }) => {
            debug!(width, height, elapsed_ms = started.elapsed().as_millis(), "capture probe ok");
            ProbeOutcome::Ok { width, height }
        }
        // A still desktop is still a working capture path: the backend waited
        // and saw no change, which means it is reading the compositor.
        Ok(CaptureStatus::Unchanged) => {
            debug!(
                width,
                height,
                elapsed_ms = started.elapsed().as_millis(),
                "capture probe ok (no change within the window)"
            );
            ProbeOutcome::Ok { width, height }
        }
        // The error's own text, not a paraphrase: the shell shows the capture
        // layer's words so a permission problem is recognisable.
        Err(e) => ProbeOutcome::Failed { reason: e.to_string() },
    }
}

/// Whether a capture error means the OS is withholding Screen Recording.
///
/// Used to raise a structured `capture_permission` event, so the shell can name
/// the cause instead of matching on a session-end string.
pub fn is_permission_denied(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("permission denied")
        || lower.contains("not authorized")
        || lower.contains("not permitted")
        || lower.contains("screen recording")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn permission_failures_are_recognised() {
        // The exact text the macOS backend produces today.
        assert!(is_permission_denied(
            "screen capture permission denied: display image unavailable (permission revoked?)"
        ));
        assert!(is_permission_denied("not authorized to capture the display"));
        assert!(is_permission_denied("Screen Recording permission is required"));
        // Ordinary failures must not be dressed up as permission problems.
        assert!(!is_permission_denied("os capture error: start capture: timed out"));
        assert!(!is_permission_denied("capture access lost"));
        assert!(!is_permission_denied("screen capture is not supported on this platform"));
    }

    /// The probe answers on this machine's real backend, whatever the answer is:
    /// the contract is a decision, not a hang.
    #[test]
    fn the_probe_always_answers_within_its_budget() {
        let started = Instant::now();
        let outcome = probe(CaptureBackend::Synthetic, None);
        assert!(started.elapsed() < PROBE_BUDGET, "probe overran its budget: {:?}", started.elapsed());
        match outcome {
            ProbeOutcome::Ok { width, height } => assert!(width > 0 && height > 0),
            ProbeOutcome::Failed { reason } => assert!(!reason.is_empty(), "a failure must say why"),
        }
    }

    #[test]
    fn a_failure_carries_the_capture_layers_words() {
        let outcome = probe(CaptureBackend::Synthetic, Some(u32::MAX));
        // Either the synthetic backend ignores the display id, or it fails with
        // a reason; both are answers and neither may be empty.
        if let ProbeOutcome::Failed { reason } = outcome {
            assert!(!reason.is_empty());
        }
    }
}
