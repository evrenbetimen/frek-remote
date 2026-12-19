//! Text clipboard sync between host and viewer.
//!
//! Images and rich formats are out of scope for this unit: only UTF-8 text
//! crosses the wire, capped and debounced so a large copy cannot flood the
//! control stream.

use std::time::{Duration, Instant};

/// Largest text worth syncing. Bigger selections are usually files or logs
/// nobody wants pasted, and the control stream is not a bulk path.
pub const MAX_CLIPBOARD_BYTES: usize = 32 * 1024;

/// Changes arriving faster than this are coalesced, so dragging a selection or
/// a burst of copies sends the final value once instead of every step.
pub const CLIPBOARD_DEBOUNCE: Duration = Duration::from_millis(150);

/// What happened to an offered clipboard value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Offer {
    /// Queued; the sender will flush it once the debounce elapses.
    Queued,
    /// Not text, or nothing to send.
    Empty,
    /// Over [`MAX_CLIPBOARD_BYTES`].
    TooLarge,
    /// Identical to what was last sent; nothing to do.
    Duplicate,
}

/// Decides what to send and when. Deliberately free of any platform call so
/// the debounce and the cap can be tested on any machine.
#[derive(Default)]
pub struct Gate {
    pending: Option<(String, Instant)>,
    last_sent: Option<u64>,
}

impl Gate {
    /// Offers a value observed on the local clipboard at `now`.
    pub fn offer(&mut self, text: &str, now: Instant) -> Offer {
        if text.is_empty() {
            return Offer::Empty;
        }
        if text.len() > MAX_CLIPBOARD_BYTES {
            return Offer::TooLarge;
        }
        if self.last_sent == Some(hash(text)) {
            return Offer::Duplicate;
        }
        self.pending = Some((text.to_owned(), now));
        Offer::Queued
    }

    /// Returns the value to send once the debounce has elapsed, if any.
    pub fn due(&mut self, now: Instant) -> Option<String> {
        let (text, at) = self.pending.as_ref()?;
        if now.saturating_duration_since(*at) < CLIPBOARD_DEBOUNCE {
            return None;
        }
        let text = text.clone();
        self.pending = None;
        self.last_sent = Some(hash(&text));
        Some(text)
    }

    /// Records a value applied from the peer, so echoing it straight back is
    /// suppressed and the two sides do not ping-pong.
    pub fn mark_applied(&mut self, text: &str) {
        self.last_sent = Some(hash(text));
        self.pending = None;
    }
}

/// Whether an incoming value may be applied.
///
/// The send side caps what it offers, but the receiver must enforce the same
/// bound: a buggy or hostile peer inside an authenticated session could
/// otherwise push an arbitrarily large string at the control stream. The record
/// is already bounded by `MAX_RECORD` before decoding, so this is a belief
/// check on top of that, and it keeps the pasteboard across a known limit.
pub fn accept_incoming(text: &str) -> bool {
    text.len() <= MAX_CLIPBOARD_BYTES
}

fn hash(text: &str) -> u64 {
    // FNV-1a: enough to spot an unchanged clipboard, and not a secret.
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for b in text.as_bytes() {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;

    fn now() -> Instant {
        Instant::now()
    }

    #[test]
    fn sends_a_changed_value_once() {
        let mut gate = Gate::default();
        let t0 = now();
        assert_eq!(gate.offer("hello", t0), Offer::Queued);
        assert_eq!(gate.due(t0 + CLIPBOARD_DEBOUNCE), Some("hello".to_owned()));
        assert_eq!(gate.due(t0 + CLIPBOARD_DEBOUNCE * 2), None);
        // Offering the same value again is a no-op.
        assert_eq!(gate.offer("hello", t0), Offer::Duplicate);
    }

    /// A burst of changes coalesces into the final value, once.
    #[test]
    fn debounce_coalesces_a_burst() {
        let mut gate = Gate::default();
        let t0 = now();
        for (i, text) in ["a", "ab", "abc", "abcd"].iter().enumerate() {
            let at = t0 + Duration::from_millis(10 * i as u64);
            assert_eq!(gate.offer(text, at), Offer::Queued);
            assert_eq!(gate.due(at), None, "must not send before the debounce elapses");
        }
        // The debounce runs from the last offer, not from the first.
        let last_offer = t0 + Duration::from_millis(30);
        assert_eq!(gate.due(last_offer + CLIPBOARD_DEBOUNCE), Some("abcd".to_owned()));
    }

    #[test]
    fn oversized_and_empty_values_are_refused() {
        let mut gate = Gate::default();
        let t0 = now();
        assert_eq!(gate.offer("", t0), Offer::Empty);
        let big = "x".repeat(MAX_CLIPBOARD_BYTES + 1);
        assert_eq!(gate.offer(&big, t0), Offer::TooLarge);
        // Exactly at the cap is allowed.
        let at_cap = "y".repeat(MAX_CLIPBOARD_BYTES);
        assert_eq!(gate.offer(&at_cap, t0), Offer::Queued);
    }

    /// The receiver refuses anything the sender's cap would have refused.
    #[test]
    fn incoming_values_are_capped() {
        assert!(accept_incoming("small"));
        assert!(accept_incoming(&"y".repeat(MAX_CLIPBOARD_BYTES)));
        assert!(!accept_incoming(&"y".repeat(MAX_CLIPBOARD_BYTES + 1)));
    }

    /// Applying a value from the peer must not echo it back.
    /// A watcher that outlives its session keeps a link sender and a
    /// pasteboard poll alive forever, so the scope must cancel on every path.
    #[test]
    fn a_session_scope_cancels_when_the_session_ends() {
        let agent = tokio_util::sync::CancellationToken::new();
        let watcher = {
            let session = session_scope(&agent);
            let token = session.token();
            assert!(!token.is_cancelled());
            token
        };
        assert!(watcher.is_cancelled(), "the session's watcher must stop with the session");
        assert!(!agent.is_cancelled(), "one session ending must not stop the agent");
    }

    #[test]
    fn stopping_the_agent_still_stops_its_session() {
        let agent = tokio_util::sync::CancellationToken::new();
        let session = session_scope(&agent);
        let token = session.token();
        agent.cancel();
        assert!(token.is_cancelled());
    }

    #[test]
    fn applied_values_do_not_echo() {
        let mut gate = Gate::default();
        let t0 = now();
        gate.mark_applied("from the peer");
        assert_eq!(gate.offer("from the peer", t0), Offer::Duplicate);
        assert_eq!(gate.due(t0 + CLIPBOARD_DEBOUNCE), None);
    }
}

/// A cancellation token that follows one session, not the whole process.
///
/// The watcher runs on a plain thread and only stops when its token is
/// cancelled, so the token has to die with the session that started it: a
/// token owned by the agent instead leaves one watcher per reconnect, each
/// still holding a link sender and still polling the pasteboard forever.
pub struct SessionScope(tokio_util::sync::CancellationToken);

impl SessionScope {
    /// The token to hand to whatever runs for this session.
    pub fn token(&self) -> tokio_util::sync::CancellationToken {
        self.0.clone()
    }
}

impl Drop for SessionScope {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// Starts a session scope under `parent`, so stopping the agent still stops the
/// session, and the session ending stops only its own work.
pub fn session_scope(parent: &tokio_util::sync::CancellationToken) -> SessionScope {
    SessionScope(parent.child_token())
}

/// Watches the local pasteboard and sends changes, while applying what the peer
/// sends. `may_send` gates the outbound direction (the viewer only sends while
/// the host has granted control); the inbound direction always applies.
///
/// `ui` and `role` are only for the `clipboard` event: it is emitted from the
/// send future itself, so a value that timed out is never reported as sent.
pub fn spawn_watcher(
    sender: crate::transport::SecureSender,
    cancel: tokio_util::sync::CancellationToken,
    gate: std::sync::Arc<std::sync::Mutex<Gate>>,
    may_send: std::sync::Arc<std::sync::atomic::AtomicBool>,
    ui: crate::ipc::UiSink,
    role: crate::ipc::SessionRole,
) -> std::io::Result<std::thread::JoinHandle<()>> {
    // The watcher is a plain thread, so it has no runtime of its own; the
    // caller's handle is how it sends without blocking on the link.
    let handle = tokio::runtime::Handle::current();
    std::thread::Builder::new().name("clipboard".into()).spawn(move || {
        use std::sync::atomic::Ordering;
        let mut last_count = platform::change_count();
        tracing::debug!(last_count, "clipboard watcher started");
        let mut tick = std::time::Instant::now();
        loop {
            if cancel.is_cancelled() {
                return;
            }
            std::thread::sleep(POLL);
            if !supported() {
                return;
            }
            let count = platform::change_count();
            if count != last_count {
                tracing::debug!(count, "clipboard changed");
                last_count = count;
                if may_send.load(Ordering::Relaxed)
                    && let Some(text) = platform::read_text()
                    && let Ok(mut gate) = gate.lock()
                {
                    gate.offer(&text, std::time::Instant::now());
                }
            }
            // Flush once the debounce has elapsed.
            let now = std::time::Instant::now();
            if now.saturating_duration_since(tick) < POLL {
                continue;
            }
            tick = now;
            let due = gate.lock().ok().and_then(|mut g| g.due(now));
            if let Some(text) = due {
                let bytes = text.len() as u32;
                tracing::debug!(bytes, "clipboard sent");
                let msg = remoti_proto::wire::WireMessage::Clipboard { text };
                // Send from this thread with a short-lived runtime handle so a
                // slow link never blocks the UI or the capture path.
                let sender = sender.clone();
                let ui = ui.clone();
                handle.spawn(async move {
                    match tokio::time::timeout(std::time::Duration::from_secs(2), sender.send(&msg)).await {
                        Ok(Ok(())) => ui.event(crate::ipc::UiEvent::Clipboard {
                            role,
                            direction: crate::ipc::ClipboardDirection::Sent,
                            bytes,
                        }),
                        _ => tracing::debug!("clipboard send timed out"),
                    }
                });
            }
        }
    })
}

/// How often the change counter is read. Cheap: it is a single integer fetch,
/// and contents are only read when the counter moves.
const POLL: Duration = Duration::from_millis(250);

/// The local pasteboard. Only text is read or written; images and rich formats
/// are out of scope for this unit.
pub mod platform {
    /// Bumped by the system whenever the pasteboard changes. Watching this is
    /// how we avoid reading clipboard contents on a timer.
    pub fn change_count() -> i64 {
        imp::change_count()
    }

    pub fn read_text() -> Option<String> {
        imp::read_text()
    }

    pub fn write_text(text: &str) {
        imp::write_text(text)
    }

    #[cfg(target_os = "macos")]
    mod imp {
        use objc2_app_kit::{NSPasteboard, NSPasteboardTypeString};
        use objc2_foundation::NSString;

        pub fn change_count() -> i64 {
            NSPasteboard::generalPasteboard().changeCount() as i64
        }

        pub fn read_text() -> Option<String> {
            // SAFETY: as above; AppKit objects are not Send, so every call takes
            // the pasteboard fresh on the calling thread.
            unsafe {
                let board = NSPasteboard::generalPasteboard();
                board.stringForType(NSPasteboardTypeString).map(|s| s.to_string())
            }
        }

        pub fn write_text(text: &str) {
            let ns = NSString::from_str(text);
            // SAFETY: as above.
            unsafe {
                let board = NSPasteboard::generalPasteboard();
                board.clearContents();
                board.setString_forType(&ns, NSPasteboardTypeString);
            }
        }
    }

    #[cfg(not(target_os = "macos"))]
    mod imp {
        pub fn change_count() -> i64 {
            0
        }

        pub fn read_text() -> Option<String> {
            None
        }

        pub fn write_text(_text: &str) {}
    }
}

/// Whether this build can move the clipboard at all, for an honest UI state.
pub fn supported() -> bool {
    cfg!(target_os = "macos")
}
