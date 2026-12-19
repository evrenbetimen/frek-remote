//! Screen capture backends.
//!
//! * Windows: DXGI Desktop Duplication (GPU copy, OS dirty rectangles).
//! * macOS: ScreenCaptureKit (12.3+, change-driven, 60 fps), falling back to
//!   CoreGraphics display capture; Screen Recording permission handling.
//! * Any OS: a synthetic test pattern for development and CI.

use std::time::Duration;

use crate::frame::{Frame, Rect};

#[cfg(windows)]
mod dxgi;
#[cfg(target_os = "macos")]
mod macos;
pub mod probe;
#[cfg(target_os = "macos")]
mod sck;
mod synthetic;

pub use synthetic::SyntheticCapturer;

#[derive(Debug, thiserror::Error)]
pub enum CaptureError {
    #[error("screen capture is not supported on this platform")]
    Unsupported,
    #[error("screen capture permission denied: {0}")]
    PermissionDenied(&'static str),
    /// Desktop switched (UAC, lock screen, mode change); recreate the capturer.
    #[error("capture access lost")]
    AccessLost,
    #[error("os capture error: {0}")]
    Os(String),
}

#[derive(Debug)]
pub enum CaptureStatus {
    /// `frame` holds new content. `dirty` are OS hints, when available.
    Updated { dirty: Option<Vec<Rect>> },
    /// Nothing changed within the timeout.
    Unchanged,
}

pub trait ScreenCapturer: Send {
    /// Audio captured alongside the screen, when the backend can produce it.
    /// Taken once: a session owns the stream for its lifetime.
    fn take_audio(&mut self) -> Option<crate::audio::device::AudioChunks> {
        None
    }

    /// Native resolution of the captured display.
    fn size(&self) -> (u32, u32);

    /// Waits up to `timeout` for a new frame and copies it into `frame`.
    fn capture(&mut self, timeout: Duration, frame: &mut Frame) -> Result<CaptureStatus, CaptureError>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum CaptureBackend {
    /// Native backend for the current OS.
    Auto,
    /// Moving test pattern; works everywhere.
    Synthetic,
}

/// Opens the primary display.
pub fn open(backend: CaptureBackend) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    open_display(backend, false, None)
}

/// Opens the primary display, attaching system audio when `audio` is set.
pub fn open_with(backend: CaptureBackend, audio: bool) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    open_display(backend, audio, None)
}

/// Opens `display` (or the primary one when the selection is gone), attaching
/// system audio when `audio` is set.
pub fn open_display(
    backend: CaptureBackend,
    audio: bool,
    display: Option<u32>,
) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    match backend {
        CaptureBackend::Synthetic => {
            tracing::info!(backend = "synthetic", "capture backend in use");
            Ok(Box::new(SyntheticCapturer::new(1280, 720)))
        }
        CaptureBackend::Auto => open_native(audio, resolve_display(display)),
    }
}

#[cfg(windows)]
fn open_native(_audio: bool, display: Option<u32>) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    // DXGI addresses adapters by output index rather than a display id; the
    // selection is passed through as-is and defaults to the first output.
    Ok(Box::new(dxgi::DxgiCapturer::new(display.unwrap_or(0))?))
}

#[cfg(target_os = "macos")]
fn open_native(audio: bool, display: Option<u32>) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    if !macos::preflight_permission() {
        return Err(CaptureError::PermissionDenied(
            "grant Screen Recording to Frek Remote in System Settings > Privacy & Security",
        ));
    }
    match sck::SckCapturer::new_with_display(audio, display) {
        Ok(c) => {
            tracing::info!(backend = "screencapturekit", "capture backend in use");
            Ok(Box::new(c))
        }
        Err(e) => {
            tracing::warn!(
                error = %e,
                backend = "coregraphics",
                "ScreenCaptureKit unavailable; using CoreGraphics capture"
            );
            Ok(Box::new(macos::CgCapturer::new()?))
        }
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
fn open_native(_audio: bool, _display: Option<u32>) -> Result<Box<dyn ScreenCapturer>, CaptureError> {
    Err(CaptureError::Unsupported)
}

/// Whether the OS currently allows this process to capture the screen.
pub fn permission_granted() -> bool {
    #[cfg(target_os = "macos")]
    {
        macos::preflight_permission()
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// Asks the OS to prompt for capture permission where that exists.
pub fn request_permission() -> bool {
    #[cfg(target_os = "macos")]
    {
        macos::request_permission()
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// One capturable display, as the agent reports it to the shell.
#[derive(Debug, Clone, PartialEq)]
pub struct Display {
    /// Stable within a boot; the value the shell sends back to select it.
    pub id: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
    /// Backing scale, so the shell can size its window sensibly.
    pub scale: f64,
    pub primary: bool,
}

/// Every display this host can capture, primary first.
///
/// Platforms without display enumeration return a single synthetic entry so a
/// caller always has something to select.
pub fn list_displays() -> Vec<Display> {
    let mut found = platform_displays();
    if found.is_empty() {
        found.push(Display { id: 0, name: "Display".to_string(), width: 0, height: 0, scale: 1.0, primary: true });
    }
    found.sort_by(|a, b| b.primary.cmp(&a.primary).then(a.id.cmp(&b.id)));
    found
}

/// The display to capture when nothing is selected: the primary one.
pub fn default_display() -> Option<u32> {
    let displays = list_displays();
    displays.iter().find(|d| d.primary).or_else(|| displays.first()).map(|d| d.id)
}

/// Resolves a requested display id against what actually exists.
///
/// A selection that has gone away (monitor unplugged, session relocated) falls
/// back to the default rather than failing the session: losing the picture
/// because a monitor was unplugged would be worse than showing another one.
pub fn resolve_display(requested: Option<u32>) -> Option<u32> {
    match requested {
        Some(id) if list_displays().iter().any(|d| d.id == id) => Some(id),
        _ => default_display(),
    }
}

#[cfg(target_os = "macos")]
fn platform_displays() -> Vec<Display> {
    macos::list_displays()
}

#[cfg(not(target_os = "macos"))]
fn platform_displays() -> Vec<Display> {
    Vec::new()
}

#[cfg(test)]
mod display_tests {
    use super::*;

    /// Whatever this machine has, the contract holds: at least one entry, and
    /// the primary one first.
    #[test]
    fn enumeration_always_yields_a_primary_first() {
        let displays = list_displays();
        assert!(!displays.is_empty(), "there must always be something to select");
        assert!(displays[0].primary, "the primary display sorts first");
    }

    /// A request for a display that exists is honoured.
    #[test]
    fn a_known_selection_is_honoured() {
        let id = list_displays()[0].id;
        assert_eq!(resolve_display(Some(id)), Some(id));
    }

    /// A request for a display that is gone falls back instead of failing.
    #[test]
    fn an_unknown_selection_falls_back_to_the_default() {
        let default = default_display();
        assert_eq!(resolve_display(Some(u32::MAX)), default);
        assert_eq!(resolve_display(None), default);
    }
}
