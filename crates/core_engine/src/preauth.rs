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
//! * a source may start [`MAX_PER_SOURCE`] handshakes per [`WINDOW`];
//! * the machine serves at most [`MAX_IN_FLIGHT`] at once;
//! * the machine serves at most [`MAX_TOTAL_PER_WINDOW`] per [`WINDOW`], so a
//!   crowd of minted ids cannot multiply the work available to an attacker.

use std::collections::HashMap;
use std::time::{Duration, Instant};

/// How long a source's attempts are counted for.
pub const WINDOW: Duration = Duration::from_secs(60);
/// Handshakes one source may start inside a window. A person reconnecting a few
/// times after a network change fits comfortably; a script cannot guess.
pub const MAX_PER_SOURCE: u32 = 5;
/// Simultaneous handshakes across all sources. Each one holds a socket, a QUIC
/// endpoint and a key exchange in flight.
pub const MAX_IN_FLIGHT: u32 = 4;
/// Ceiling for the whole machine inside a window, however many ids ask.
pub const MAX_TOTAL_PER_WINDOW: u32 = 30;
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
    window_start: Instant,
    attempts: u32,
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
        let entry =
            self.sources.entry(source.to_string()).or_insert(Source { window_start: now, attempts: 0, seen: now });
        entry.seen = now;
        if now.duration_since(entry.window_start) >= WINDOW {
            entry.window_start = now;
            entry.attempts = 0;
        }
        if entry.attempts >= MAX_PER_SOURCE {
            return Err(Refusal::Source { retry_in: remaining(entry.window_start, now) });
        }
        entry.attempts += 1;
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

    #[test]
    fn a_person_reconnecting_is_never_blocked() {
        let (mut l, t0) = limiter();
        for i in 0..MAX_PER_SOURCE {
            let ticket = l.admit("111222333", t0 + Duration::from_secs(u64::from(i) * 2)).expect("allowed");
            l.release(ticket);
        }
    }

    #[test]
    fn a_script_is_stopped_and_told_when_to_return() {
        let (mut l, t0) = limiter();
        for _ in 0..MAX_PER_SOURCE {
            let t = l.admit("111222333", t0).expect("allowed");
            l.release(t);
        }
        match l.admit("111222333", t0 + Duration::from_secs(1)) {
            Err(Refusal::Source { retry_in }) => {
                assert!(retry_in <= WINDOW && retry_in > Duration::from_secs(50), "{retry_in:?}");
            }
            other => panic!("expected a source refusal, got {other:?}"),
        }
        // The window rolls over and the source is welcome again.
        assert!(l.admit("111222333", t0 + WINDOW).is_ok());
    }

    #[test]
    fn one_budget_does_not_block_a_different_person() {
        let (mut l, t0) = limiter();
        for _ in 0..MAX_PER_SOURCE {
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
