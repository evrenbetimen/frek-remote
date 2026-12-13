//! What a stranger may cost this machine before proving anything.
//!
//! An offer is free to send and expensive to serve: decoding it is bounded by
//! its size, but honouring it means SPAKE2, an X25519 agreement and an ML-KEM
//! encapsulation, plus a UDP socket and a QUIC endpoint. The signaling server
//! authenticates *who* is asking but not *whether they may keep asking*, and a
//! device id costs one ephemeral keypair, so the only defence that means
//! anything is a budget per source plus a ceiling on the whole machine.
//!
//! Three limits, all of them about work rather than about failure counting:
//! * a source may burst [`SOURCE_BURST`] handshakes and then sustain
//!   [`SOURCE_REFILL`] one every so often;
//! * the machine serves at most [`MAX_IN_FLIGHT`] at once;
//! * the machine serves at most [`MAX_TOTAL_PER_WINDOW`] per [`WINDOW`], so a
//!   crowd of minted ids cannot multiply the work available to an attacker.
//!
//! The per-source numbers are set by the *honest* cadence, not the attacker's.
//! A viewer reconnecting after a network change follows the backoff ladder
//! 0.5, 1, 2, 4, 8, 10, 10… which is about ten attempts in the first minute and
//! one every ten seconds after that; a budget that refused that would break the
//! very case reconnects exist for. So a source gets a burst of ten and then one
//! every five seconds — far below what a script wants, far above what a person
//! needs.

use std::collections::HashMap;
use std::time::{Duration, Instant};

/// How long the machine-wide attempt count is kept for.
pub const WINDOW: Duration = Duration::from_secs(60);
/// Handshakes a source may start back to back: the viewer's reconnect ladder
/// spends about ten attempts inside the first minute.
pub const SOURCE_BURST: u32 = 10;
/// After the burst, one handshake per this interval.
pub const SOURCE_REFILL: Duration = Duration::from_secs(5);
/// Simultaneous handshakes across all sources. Each one holds a socket, a QUIC
/// endpoint and a key exchange in flight.
pub const MAX_IN_FLIGHT: u32 = 4;
/// Ceiling for the whole machine inside a window, however many ids ask. At one
/// handshake a second of key-exchange work this is well inside what a host can
/// absorb while still doing its real job.
pub const MAX_TOTAL_PER_WINDOW: u32 = 60;
/// Forget a quiet source after this, so the map cannot grow without bound.
const FORGET_AFTER: Duration = Duration::from_secs(600);

/// Why an offer was not served. Everything here is logged: a refusal the user
/// cannot see is indistinguishable from a broken product.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// This source is over its budget; it may try again after `retry_in`.
    Source { retry_in: Duration },
    /// The machine is already handshaking with as many peers as it will.
    Busy,
    /// The machine's own budget for the window is spent.
    Total { retry_in: Duration },
}

impl Refusal {
    /// Short reason for the log and the rejection sent to the peer.
    pub fn reason(&self) -> &'static str {
        match self {
            Refusal::Source { .. } => "source over its handshake budget",
            Refusal::Busy => "too many handshakes in flight",
            Refusal::Total { .. } => "machine handshake budget spent",
        }
    }
}

/// Permission to serve one handshake. It must be handed back to
/// [`PreAuthLimiter::release`] when the handshake finishes, whatever the
/// outcome: the limiter lives in the agent loop and a ticket cannot borrow it,
/// so the pairing cannot be a destructor. A ticket that is never returned looks
/// like a stuck handshake, which is what the in-flight cap survives and what the
/// agent's expiry sweep cleans up.
#[derive(Debug)]
pub struct Ticket {
    _private: (),
}

#[derive(Debug)]
struct Source {
    /// Tokens left in this source's bucket.
    tokens: f64,
    /// When the bucket was last refilled.
    refilled_at: Instant,
    /// Last time this source asked for anything.
    seen: Instant,
}

/// Admission control for the pre-authentication path.
#[derive(Debug)]
pub struct PreAuthLimiter {
    sources: HashMap<String, Source>,
    total_window_start: Instant,
    total: u32,
    in_flight: u32,
    last_sweep: Instant,
}

impl Default for PreAuthLimiter {
    fn default() -> Self {
        Self::new()
    }
}

impl PreAuthLimiter {
    pub fn new() -> Self {
        let now = Instant::now();
        Self { sources: HashMap::new(), total_window_start: now, total: 0, in_flight: 0, last_sweep: now }
    }

    /// Asks whether this source may start a handshake now. A refusal is free:
    /// nothing has been allocated for the peer.
    pub fn admit(&mut self, source: &str, now: Instant) -> Result<Ticket, Refusal> {
        self.sweep(now);
        if self.in_flight >= MAX_IN_FLIGHT {
            return Err(Refusal::Busy);
        }
        if now.duration_since(self.total_window_start) >= WINDOW {
            self.total_window_start = now;
            self.total = 0;
        }
        if self.total >= MAX_TOTAL_PER_WINDOW {
            return Err(Refusal::Total { retry_in: remaining(self.total_window_start, now) });
        }
        let entry = self.sources.entry(source.to_string()).or_insert(Source {
            tokens: f64::from(SOURCE_BURST),
            refilled_at: now,
            seen: now,
        });
        // Refill before deciding, so a source that waited gets its token back.
        let elapsed = now.duration_since(entry.refilled_at);
        if elapsed >= SOURCE_REFILL {
            let gained = (elapsed.as_secs_f64() / SOURCE_REFILL.as_secs_f64()).floor();
            entry.tokens = (entry.tokens + gained).min(f64::from(SOURCE_BURST));
            entry.refilled_at += SOURCE_REFILL * gained as u32;
        }
        entry.seen = now;
        if entry.tokens < 1.0 {
            let waited = now.duration_since(entry.refilled_at);
            return Err(Refusal::Source { retry_in: SOURCE_REFILL.saturating_sub(waited) });
        }
        entry.tokens -= 1.0;
        self.total += 1;
        self.in_flight += 1;
        Ok(Ticket { _private: () })
    }

    /// Returns the capacity a ticket held. Takes the ticket so a handshake can
    /// only give back what it was given, once.
    pub fn release(&mut self, _ticket: Ticket) {
        self.in_flight = self.in_flight.saturating_sub(1);
    }

    /// Handshakes currently in flight (for logs and tests).
    pub fn in_flight(&self) -> u32 {
        self.in_flight
    }

    /// Drops sources that have been quiet for a while, keeping the map bounded
    /// no matter how many ids an attacker mints.
    fn sweep(&mut self, now: Instant) {
        if now.duration_since(self.last_sweep) < Duration::from_secs(60) {
            return;
        }
        self.last_sweep = now;
        self.sources.retain(|_, s| now.duration_since(s.seen) < FORGET_AFTER);
    }
}

fn remaining(window_start: Instant, now: Instant) -> Duration {
    WINDOW.saturating_sub(now.duration_since(window_start))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limiter() -> (PreAuthLimiter, Instant) {
        (PreAuthLimiter::new(), Instant::now())
    }

    /// The test that would have caught the regression: a viewer retrying on the
    /// backoff ladder must never be refused, however long the outage lasts.
    /// 0.5, 1, 2, 4, 8, 10, 10… is what `backoff_for` in the viewer produces.
    #[test]
    fn a_viewer_retrying_at_the_backoff_cadence_is_never_refused() {
        let (mut l, t0) = limiter();
        let mut at = Duration::ZERO;
        let mut backoff = Duration::from_millis(500);
        for attempt in 1..=60 {
            assert!(
                l.admit("111222333", t0 + at).is_ok(),
                "attempt {attempt} at {at:?} was refused; the host is fighting its own user"
            );
            // Release immediately: a refused handshake is not in flight.
            l.release(Ticket { _private: () });
            at += backoff;
            backoff = (backoff * 2).min(Duration::from_secs(10));
        }
    }

    #[test]
    fn a_script_is_stopped_and_told_when_to_return() {
        let (mut l, t0) = limiter();
        for _ in 0..SOURCE_BURST {
            let t = l.admit("111222333", t0).expect("the burst is allowed");
            l.release(t);
        }
        match l.admit("111222333", t0) {
            Err(Refusal::Source { retry_in }) => {
                assert!(retry_in <= SOURCE_REFILL, "a source waits at most one refill, got {retry_in:?}");
            }
            other => panic!("expected a source refusal, got {other:?}"),
        }
        // One refill interval and the source may try again.
        assert!(l.admit("111222333", t0 + SOURCE_REFILL).is_ok());
    }

    #[test]
    fn a_sustained_flood_is_cut_to_the_refill_rate() {
        let (mut l, t0) = limiter();
        let mut served = 0;
        // Ten thousand attempts inside one minute: a script at full speed.
        for i in 0..10_000u32 {
            let at = t0 + Duration::from_millis(u64::from(i) * 6);
            if let Ok(t) = l.admit("111222333", at) {
                served += 1;
                l.release(t);
            }
        }
        // Twelve a minute sustained, plus the burst, is the whole budget.
        assert!(served <= SOURCE_BURST + 12, "served {served} in a minute");
        assert!(served >= SOURCE_BURST, "the burst must be usable");
    }

    #[test]
    fn one_budget_does_not_block_a_different_person() {
        let (mut l, t0) = limiter();
        for _ in 0..SOURCE_BURST {
            let t = l.admit("111222333", t0).unwrap();
            l.release(t);
        }
        assert!(l.admit("444555666", t0).is_ok());
    }

    #[test]
    fn simultaneous_handshakes_are_capped() {
        let (mut l, t0) = limiter();
        let mut held = Vec::new();
        for i in 0..MAX_IN_FLIGHT {
            held.push(l.admit(&format!("90000000{i}"), t0).expect("within the in-flight cap"));
        }
        assert_eq!(l.in_flight(), MAX_IN_FLIGHT);
        assert_eq!(l.admit("900000009", t0).unwrap_err(), Refusal::Busy);
        let first = held.remove(0);
        l.release(first);
        assert!(l.admit("900000009", t0).is_ok());
    }

    #[test]
    fn minting_new_ids_does_not_multiply_the_work() {
        let (mut l, t0) = limiter();
        let mut served = 0;
        for i in 0..(MAX_TOTAL_PER_WINDOW + 20) {
            match l.admit(&format!("{:09}", 100_000_000 + i), t0) {
                Ok(t) => {
                    served += 1;
                    l.release(t);
                }
                Err(Refusal::Total { .. }) => break,
                Err(other) => panic!("unexpected {other:?}"),
            }
        }
        assert_eq!(served, MAX_TOTAL_PER_WINDOW, "a crowd of ids must not buy more handshakes");
        // And the ceiling resets with the window.
        assert!(l.admit("123123123", t0 + WINDOW).is_ok());
    }

    #[test]
    fn quiet_sources_are_forgotten() {
        let (mut l, t0) = limiter();
        let t = l.admit("111222333", t0).unwrap();
        l.release(t);
        assert_eq!(l.sources.len(), 1);
        let later = t0 + FORGET_AFTER + Duration::from_secs(120);
        let t = l.admit("444555666", later).unwrap();
        l.release(t);
        assert!(!l.sources.contains_key("111222333"), "a source quiet for ten minutes is not worth remembering");
    }
}
