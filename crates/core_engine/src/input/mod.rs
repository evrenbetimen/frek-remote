//! Remote input: sanitization plus OS-level injection.
//!
//! Every event from the viewer passes through [`InputSanitizer`] before it can
//! reach [`InputInjector`]. Only [`SafeEvent`]s, which are already clamped,
//! rate-limited and policy-checked, can be injected.

#[cfg(target_os = "macos")]
mod macos;
mod sanitize;
#[cfg(windows)]
mod windows;

pub use sanitize::{Chord, InputPolicy, InputSanitizer, Modifiers, SafeEvent};

#[derive(Debug, thiserror::Error)]
pub enum InjectError {
    #[error("input injection is not supported on this platform")]
    Unsupported,
    #[error("input injection permission denied: {0}")]
    PermissionDenied(&'static str),
    #[error("os input error: {0}")]
    Os(String),
}

pub trait InputInjector: Send {
    fn inject(&mut self, event: &SafeEvent) -> Result<(), InjectError>;
}

/// Native injector for the current OS.
///
/// `REMOTI_NO_INJECT=1` forces the unsupported path: the input proof harness
/// runs both peers on one machine, where injected events would otherwise land
/// back in the viewer's own stage.
pub fn native() -> Result<Box<dyn InputInjector>, InjectError> {
    if std::env::var_os("REMOTI_NO_INJECT").is_some() {
        return Err(InjectError::Unsupported);
    }
    #[cfg(windows)]
    {
        Ok(Box::new(windows::SendInputInjector::new()))
    }
    #[cfg(target_os = "macos")]
    {
        Ok(Box::new(macos::CgEventInjector::new()?))
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        Err(InjectError::Unsupported)
    }
}

/// Asks the OS for input-injection permission, prompting when it can.
pub fn request_permission() -> bool {
    #[cfg(target_os = "macos")]
    {
        macos::request_accessibility()
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// Whether the OS lets this process inject input (macOS Accessibility).
pub fn permission_granted() -> bool {
    #[cfg(target_os = "macos")]
    {
        macos::accessibility_trusted()
    }
    #[cfg(not(target_os = "macos"))]
    {
        true
    }
}

/// Injector that keeps trying to build the native one. A permission granted
/// after the session started then takes effect on the next event instead of
/// requiring the host to be restarted.
pub struct RetryingInjector {
    inner: Option<Box<dyn InputInjector>>,
    on_ready: Option<Box<dyn FnOnce() + Send>>,
}

impl RetryingInjector {
    pub fn new(on_ready: Option<Box<dyn FnOnce() + Send>>) -> Self {
        Self { inner: None, on_ready }
    }
}

impl InputInjector for RetryingInjector {
    fn inject(&mut self, event: &SafeEvent) -> Result<(), InjectError> {
        if self.inner.is_none() {
            self.inner = Some(native()?);
            if let Some(ready) = self.on_ready.take() {
                ready();
            }
        }
        match self.inner.as_mut() {
            Some(injector) => injector.inject(event),
            None => Err(InjectError::Unsupported),
        }
    }
}

/// Injector that only logs; used for unsupported OSes.
pub struct NullInjector;

impl InputInjector for NullInjector {
    fn inject(&mut self, event: &SafeEvent) -> Result<(), InjectError> {
        tracing::trace!(?event, "input discarded (no injector)");
        Ok(())
    }
}

#[cfg(test)]
mod retry_tests {
    use super::*;

    /// The retrying injector must report the platform's error instead of
    /// pretending the event landed, so the UI can show a real reason.
    #[test]
    fn reports_the_platform_error_until_it_can_inject() {
        let mut injector = RetryingInjector::new(None);
        let event = SafeEvent::MouseMove { x: 0.5, y: 0.5 };
        match injector.inject(&event) {
            Ok(()) => assert!(permission_granted(), "only injects when permission exists"),
            Err(InjectError::PermissionDenied(_)) | Err(InjectError::Unsupported) => {}
            Err(e) => panic!("unexpected error: {e}"),
        }
    }
}
