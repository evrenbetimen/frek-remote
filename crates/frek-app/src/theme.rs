//! Palette carried over from `apps/desktop/src/renderer/styles.css` so the two
//! shells look like the same product.

use gpui::{Rgba, rgb};

const BG: u32 = 0x0b0d12;
const SURFACE: u32 = 0x12151c;
const SURFACE_2: u32 = 0x181c25;
const BORDER: u32 = 0x232836;
const TEXT: u32 = 0xe7e9ee;
const MUTED: u32 = 0x8a91a3;
const ACCENT: u32 = 0x5b8cff;
const ACCENT_STRONG: u32 = 0x3f74ff;
const OK: u32 = 0x34c77b;
const WARN: u32 = 0xf2b84b;
const DANGER: u32 = 0xff5d5d;
const PILL: u32 = 0x1f2a44;
const PILL_TEXT: u32 = 0xa9c1ff;

pub fn bg() -> Rgba {
    rgb(BG)
}

pub fn surface() -> Rgba {
    rgb(SURFACE)
}

pub fn surface_2() -> Rgba {
    rgb(SURFACE_2)
}

pub fn border() -> Rgba {
    rgb(BORDER)
}

pub fn text() -> Rgba {
    rgb(TEXT)
}

pub fn muted() -> Rgba {
    rgb(MUTED)
}

pub fn accent() -> Rgba {
    rgb(ACCENT)
}

pub fn accent_strong() -> Rgba {
    rgb(ACCENT_STRONG)
}

pub fn ok() -> Rgba {
    rgb(OK)
}

pub fn warn() -> Rgba {
    rgb(WARN)
}

pub fn danger() -> Rgba {
    rgb(DANGER)
}

pub fn pill() -> Rgba {
    rgb(PILL)
}

pub fn pill_text() -> Rgba {
    rgb(PILL_TEXT)
}

pub const MONO: &str = "Menlo";
pub const RADIUS: f32 = 12.0;
