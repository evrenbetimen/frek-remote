//! Resolution scaling for a link that cannot carry the screen.
//!
//! The rate controller decides bitrate and frame rate, but a frame rate has a
//! floor (below ~10 fps a remote desktop stops feeling interactive) and the
//! capture size does not move on its own. That leaves one dial unmanaged: at the
//! default floor of 300 kbit/s a 3024×1964 Retina screen would get about
//! 0.002 bits per pixel per frame, which is not a picture, it is an impression.
//!
//! So the encoder's input is downscaled by an integer factor when the budget is
//! too small for the native pixels, and upscaled back to full resolution when
//! the budget returns. Degrading is immediate; recovering waits, because
//! flapping between two resolutions costs a keyframe and a decoder restart each
//! way.

use std::time::{Duration, Instant};

/// Bits per pixel per frame below which the picture stops being a picture.
/// Screen content survives lower than camera content because most of it is flat,
/// but under ~0.035 even text starts to smear: 1080p30 at 2.5 Mbit/s sits right
/// at the line, and 1080p60 at 4 Mbit/s falls under it.
pub const MIN_BPP: f64 = 0.035;
/// A resolution step up must hold this long, which is long enough that a single
/// burst of loss cannot start a flap.
pub const RECOVER_HOLD: Duration = Duration::from_secs(3);
/// Never shrink below a third: past that, text is gone regardless of bitrate and
/// the viewer is better off with a smaller frame rate instead.
pub const MAX_FACTOR: u32 = 3;
/// Below this many pixels the frame is not worth sending.
pub const MIN_SIDE: u32 = 320;

/// Chooses the downscale factor from the current link budget.
#[derive(Debug)]
pub struct ScaleAdvisor {
    factor: u32,
    /// A finer factor that has to survive [`RECOVER_HOLD`] before it applies.
    pending: Option<(u32, Instant)>,
}

impl Default for ScaleAdvisor {
    fn default() -> Self {
        Self::new()
    }
}

impl ScaleAdvisor {
    pub fn new() -> Self {
        Self { factor: 1, pending: None }
    }

    /// Current factor; 1 means native resolution.
    pub fn factor(&self) -> u32 {
        self.factor
    }

    /// Feeds the current budget. Returns the new factor when it should change.
    /// `width` and `height` are the **native** capture dimensions.
    pub fn observe(&mut self, bitrate_bps: u32, fps: u16, width: u32, height: u32, now: Instant) -> Option<u32> {
        if width < MIN_SIDE * 2 || height < MIN_SIDE * 2 {
            // Small capture: there is nothing to give back.
            if self.factor != 1 {
                self.factor = 1;
                self.pending = None;
                return Some(1);
            }
            return None;
        }
        let wanted = factor_for(bitrate_bps, fps, width, height);
        if wanted == self.factor {
            self.pending = None;
            return None;
        }
        if wanted > self.factor {
            // Degrading: take it now, a worse picture beats a stalled one.
            self.factor = wanted;
            self.pending = None;
            return Some(wanted);
        }
        // Recovering: only after the budget has held.
        match self.pending {
            Some((f, since)) if f == wanted => {
                if now.duration_since(since) >= RECOVER_HOLD {
                    self.factor = wanted;
                    self.pending = None;
                    Some(wanted)
                } else {
                    None
                }
            }
            _ => {
                self.pending = Some((wanted, now));
                None
            }
        }
    }
}

/// The smallest factor that clears [`MIN_BPP`], or [`MAX_FACTOR`] when even that
/// cannot.
pub fn factor_for(bitrate_bps: u32, fps: u16, width: u32, height: u32) -> u32 {
    let pixels = f64::from(width.max(1)) * f64::from(height.max(1));
    let fps = f64::from(fps.max(1));
    let budget = f64::from(bitrate_bps.max(1));
    for factor in 1..=MAX_FACTOR {
        let f = f64::from(factor);
        let scaled = pixels / (f * f);
        if budget / (fps * scaled) >= MIN_BPP {
            return factor;
        }
    }
    MAX_FACTOR
}

/// Output dimensions for a factor, kept even for 4:2:0 encoding.
pub fn scaled_dims(width: u32, height: u32, factor: u32) -> (u32, u32) {
    let f = factor.max(1);
    let w = (width / f) & !1;
    let h = (height / f) & !1;
    (w.max(2), h.max(2))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_healthy_link_keeps_native_resolution() {
        assert_eq!(factor_for(6_000_000, 30, 1920, 1080), 1);
        assert_eq!(factor_for(4_000_000, 30, 1920, 1080), 1);
        assert_eq!(factor_for(20_000_000, 60, 1920, 1080), 1);
        assert_eq!(factor_for(8_000_000, 60, 1280, 720), 1);
    }

    #[test]
    fn a_thin_budget_for_the_frame_rate_scales_before_it_stutters() {
        // 1080p60 at 4 Mbit/s is 0.032 bpp: either fewer pixels or fewer frames,
        // and the controller already owns the frame rate.
        assert_eq!(factor_for(4_000_000, 60, 1920, 1080), 2);
        // The same budget at 30 fps is fine at native resolution.
        assert_eq!(factor_for(4_000_000, 30, 1920, 1080), 1);
    }

    #[test]
    fn a_starved_link_shrinks_the_frame() {
        // The old floor: 300 kbit/s at 10 fps on a Retina screen.
        assert_eq!(factor_for(300_000, 10, 3024, 1964), MAX_FACTOR);
        // Half the pixels are enough at four times the budget.
        assert_eq!(factor_for(1_200_000, 10, 3024, 1964), 2);
    }

    #[test]
    fn degrading_is_immediate_and_recovery_waits() {
        let t0 = Instant::now();
        let mut advisor = ScaleAdvisor::new();
        assert_eq!(advisor.observe(300_000, 10, 3024, 1964, t0), Some(MAX_FACTOR));
        // A good budget arrives: nothing changes until it has held.
        assert_eq!(advisor.observe(20_000_000, 30, 3024, 1964, t0), None);
        assert_eq!(advisor.observe(20_000_000, 30, 3024, 1964, t0 + RECOVER_HOLD / 2), None);
        assert_eq!(advisor.observe(20_000_000, 30, 3024, 1964, t0 + RECOVER_HOLD), Some(1));
    }

    #[test]
    fn a_brief_good_sample_does_not_start_a_flap() {
        let t0 = Instant::now();
        let mut advisor = ScaleAdvisor::new();
        advisor.observe(300_000, 10, 3024, 1964, t0);
        // Good, then bad again before the hold expires.
        advisor.observe(20_000_000, 30, 3024, 1964, t0);
        assert_eq!(advisor.observe(300_000, 10, 3024, 1964, t0 + Duration::from_secs(1)), None);
        assert_eq!(advisor.factor(), MAX_FACTOR);
    }

    #[test]
    fn scaled_dimensions_stay_even_and_positive() {
        assert_eq!(scaled_dims(3024, 1964, 1), (3024, 1964));
        assert_eq!(scaled_dims(3024, 1964, 2), (1512, 982));
        assert_eq!(scaled_dims(3024, 1964, 3), (1008, 654));
        assert_eq!(scaled_dims(3, 3, 3), (2, 2));
    }
}
