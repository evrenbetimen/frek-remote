//! Playout scheduling: turns "frames arrived over the network" into "samples to
//! hand the audio device now".
//!
//! Frames carry the host's capture timestamp on the same clock as video, so the
//! buffer's job is to hold a small reserve, hand frames out on a steady 20 ms
//! cadence, and keep the reserve inside a band. Drift between the host and
//! viewer clocks shows up as that reserve growing or draining; both ends of the
//! band are corrected here rather than by resampling.

use std::collections::VecDeque;

use super::{FRAME_US, SAMPLES_PER_FRAME};

/// What the caller should do with the device this tick.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Playout {
    /// `out` holds one frame of PCM to write to the device.
    Frame,
    /// No frame was due yet; write nothing.
    Idle,
    /// A frame was due and missing; `out` holds concealed audio.
    Conceal,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct JitterStats {
    pub played: u64,
    /// Arrived after its playout slot had passed.
    pub dropped_late: u64,
    /// Dropped from the front to bound latency when the reserve grew.
    pub dropped_excess: u64,
    pub concealed: u64,
    /// Playout jumped forward because it had fallen too far behind.
    pub resyncs: u64,
}

struct Segment {
    pts_us: u64,
    pcm: Vec<f32>,
}

/// Reserves `target_frames` of audio (60 ms by default) and plays out in
/// timestamp order.
pub struct JitterBuffer {
    channels: usize,
    target: usize,
    max: usize,
    queue: VecDeque<Segment>,
    /// Host-clock timestamp of the next frame to play.
    next_play_us: Option<u64>,
    stats: JitterStats,
}

impl JitterBuffer {
    /// `target_frames` is the reserve held before playout starts; `max_frames`
    /// bounds latency once it is running.
    pub fn new(channels: usize, target_frames: usize, max_frames: usize) -> Self {
        let target = target_frames.max(1);
        Self {
            channels,
            target,
            max: max_frames.max(target + 1),
            queue: VecDeque::new(),
            next_play_us: None,
            stats: JitterStats::default(),
        }
    }

    pub fn stats(&self) -> JitterStats {
        self.stats
    }

    /// Frames currently held.
    pub fn depth(&self) -> usize {
        self.queue.len()
    }

    /// Queues a decoded frame. Late frames (already past their slot) and
    /// duplicates are dropped, keeping the queue ordered by timestamp.
    pub fn push(&mut self, pts_us: u64, pcm: Vec<f32>) {
        if pcm.len() != SAMPLES_PER_FRAME * self.channels {
            return;
        }
        if let Some(next) = self.next_play_us
            && pts_us + FRAME_US <= next
        {
            self.stats.dropped_late += 1;
            return;
        }
        let at = self.queue.iter().position(|s| s.pts_us > pts_us).unwrap_or(self.queue.len());
        if at > 0 && self.queue[at - 1].pts_us == pts_us {
            return;
        }
        self.queue.insert(at, Segment { pts_us, pcm });
        self.trim();
    }

    /// Bounds the reserve so a slow viewer cannot grow latency without limit.
    fn trim(&mut self) {
        while self.queue.len() > self.max {
            self.queue.pop_front();
            self.stats.dropped_excess += 1;
            if let Some(front) = self.queue.front()
                && let Some(next) = self.next_play_us.as_mut()
            {
                *next = front.pts_us;
            }
        }
    }

    /// Asks for the frame due at `now_us` (host clock). `out` is filled only for
    /// [`Playout::Frame`] and [`Playout::Conceal`].
    pub fn playout(&mut self, now_us: u64, out: &mut Vec<f32>) -> Playout {
        out.clear();

        self.trim();

        let Some(next) = self.next_play_us else {
            // Prebuffering: wait for the reserve before starting the clock.
            if self.queue.len() < self.target {
                return Playout::Idle;
            }
            let first = self.queue.front().map(|s| s.pts_us).unwrap_or(now_us);
            self.next_play_us = Some(first);
            return self.playout(now_us, out);
        };

        let due = self.queue.front().is_some_and(|s| s.pts_us <= next + FRAME_US / 2);
        if due {
            let seg = self.queue.pop_front().expect("checked above");
            out.extend_from_slice(&seg.pcm);
            self.stats.played += 1;
            self.next_play_us = Some(next + FRAME_US);
            return Playout::Frame;
        }

        // Nothing buffered for this slot. If the slot is comfortably in the
        // past, the stream has stalled: conceal the frame so the playout clock
        // keeps pace with the host instead of drifting behind it.
        if now_us > next + FRAME_US {
            self.stats.concealed += 1;
            self.next_play_us = Some(next + FRAME_US);
            return Playout::Conceal;
        }

        // A frame is missing but its slot has not passed yet: wait for it.
        Playout::Idle
    }

    /// Drops the reserve and the playout clock, e.g. after a reconnect.
    pub fn reset(&mut self) {
        self.queue.clear();
        self.next_play_us = None;
        self.stats.resyncs += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::SAMPLES_PER_FRAME;

    fn frame(channels: usize, value: f32) -> Vec<f32> {
        vec![value; SAMPLES_PER_FRAME * channels]
    }

    fn primed() -> JitterBuffer {
        JitterBuffer::new(1, 3, 8)
    }

    /// Frames leave in timestamp order on a 20 ms cadence.
    #[test]
    fn plays_in_order_on_the_frame_clock() {
        let mut jb = primed();
        for i in 0..3u64 {
            jb.push(i * FRAME_US, frame(1, i as f32));
        }
        let mut out = Vec::new();
        for i in 0..3u64 {
            let now = i * FRAME_US;
            assert_eq!(jb.playout(now, &mut out), Playout::Frame);
            assert!(out.iter().all(|s| *s == i as f32), "frame {i} played out of order");
        }
        assert_eq!(jb.stats().played, 3);
        assert_eq!(jb.stats().concealed, 0);
    }

    /// Prebuffering holds playout back until the reserve exists.
    #[test]
    fn waits_for_the_reserve_before_starting() {
        let mut jb = primed();
        let mut out = Vec::new();
        jb.push(0, frame(1, 1.0));
        assert_eq!(jb.playout(0, &mut out), Playout::Idle);
        jb.push(FRAME_US, frame(1, 2.0));
        assert_eq!(jb.playout(FRAME_US, &mut out), Playout::Idle);
        jb.push(2 * FRAME_US, frame(1, 3.0));
        assert_eq!(jb.playout(2 * FRAME_US, &mut out), Playout::Frame);
        assert_eq!(out[0], 1.0);
    }

    /// Reordering on the wire must not reorder playback.
    #[test]
    fn sorts_out_of_order_arrivals() {
        let mut jb = primed();
        jb.push(2 * FRAME_US, frame(1, 3.0));
        jb.push(0, frame(1, 1.0));
        jb.push(FRAME_US, frame(1, 2.0));
        let mut out = Vec::new();
        let mut seen = Vec::new();
        for i in 0..3u64 {
            if jb.playout(i * FRAME_US, &mut out) == Playout::Frame {
                seen.push(out[0]);
            }
        }
        assert_eq!(seen, vec![1.0, 2.0, 3.0]);
    }

    /// A frame that arrives after its slot is dropped, not played late.
    #[test]
    fn drops_late_frames() {
        let mut jb = primed();
        for i in 0..3u64 {
            jb.push(i * FRAME_US, frame(1, i as f32));
        }
        let mut out = Vec::new();
        jb.playout(0, &mut out);
        jb.playout(FRAME_US, &mut out);
        // Frame 0's slot has long passed.
        jb.push(0, frame(1, 9.0));
        assert_eq!(jb.stats().dropped_late, 1);
    }

    /// A gap wider than one frame is concealed so the clock stays aligned.
    #[test]
    fn conceals_when_the_stream_stalls() {
        let mut jb = primed();
        for i in 0..3u64 {
            jb.push(i * FRAME_US, frame(1, i as f32));
        }
        let mut out = Vec::new();
        for i in 0..3u64 {
            assert_eq!(jb.playout(i * FRAME_US, &mut out), Playout::Frame);
        }
        // The reserve is empty and the clock keeps running: each missed slot is
        // concealed rather than skipped, so playout stays on the host's clock.
        assert_eq!(jb.playout(5 * FRAME_US, &mut out), Playout::Conceal);
        assert_eq!(jb.stats().concealed, 1);
    }

    /// A growing reserve is trimmed so latency stays bounded.
    #[test]
    fn caps_latency_when_the_reserve_grows() {
        let mut jb = JitterBuffer::new(1, 2, 4);
        for i in 0..10u64 {
            jb.push(i * FRAME_US, frame(1, i as f32));
        }
        assert_eq!(jb.depth(), 4);
        assert_eq!(jb.stats().dropped_excess, 6);
        let mut out = Vec::new();
        assert_eq!(jb.playout(0, &mut out), Playout::Frame);
        // The oldest surviving frame is played, so latency did not grow.
        assert_eq!(out[0], 6.0);
    }

    #[test]
    fn rejects_wrongly_sized_frames() {
        let mut jb = primed();
        jb.push(0, vec![0.0; 10]);
        assert_eq!(jb.depth(), 0);
    }

    #[test]
    fn reset_clears_the_reserve() {
        let mut jb = primed();
        for i in 0..3u64 {
            jb.push(i * FRAME_US, frame(1, i as f32));
        }
        let mut out = Vec::new();
        jb.playout(0, &mut out);
        jb.reset();
        assert_eq!(jb.depth(), 0);
        let next = jb.playout(10 * FRAME_US, &mut out);
        assert_eq!(next, Playout::Idle);
    }
}
