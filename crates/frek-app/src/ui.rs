//! Small widget layer: a single-line text field and the button/card pieces the
//! shell composes. Everything here is plain GPUI elements, no design system.

pub mod text_field;

pub use text_field::TextField;

use gpui::{
    AnyElement, ClickEvent, Context, Div, ElementId, FontWeight, IntoElement, SharedString, Window, div, prelude::*,
    px, rgb, rgba,
};

use crate::theme;

#[derive(Clone, Copy, PartialEq)]
pub enum ButtonKind {
    Primary,
    Ghost,
    Danger,
    Subtle,
}

/// A button. Disabled buttons keep their slot (like the React build) but drop
/// the click handler and dim.
pub fn button<T: 'static>(
    cx: &mut Context<T>,
    id: &'static str,
    label: impl Into<SharedString>,
    kind: ButtonKind,
    enabled: bool,
    on_click: impl Fn(&mut T, &ClickEvent, &mut Window, &mut Context<T>) + 'static,
) -> AnyElement {
    let (background, text_color, border) = match kind {
        ButtonKind::Primary => (theme::accent(), rgb(0xffffff), theme::accent()),
        ButtonKind::Ghost => (rgba(0x00000000), theme::text(), theme::border()),
        ButtonKind::Danger => (rgba(0x00000000), theme::danger(), theme::border()),
        ButtonKind::Subtle => (theme::surface_2(), theme::text(), theme::surface_2()),
    };
    let base = div()
        .id(ElementId::Name(format!("{id}-button").into()))
        .flex()
        .items_center()
        .justify_center()
        .h(px(34.))
        .px(px(14.))
        .rounded(px(8.))
        .bg(background)
        .text_color(text_color)
        .text_size(px(13.))
        .font_weight(FontWeight::SEMIBOLD)
        .border_1()
        .border_color(border)
        .child(label.into());
    if !enabled {
        return base.opacity(0.45).into_any_element();
    }
    let hover = match kind {
        ButtonKind::Primary => theme::accent_strong(),
        _ => theme::surface_2(),
    };
    base.cursor_pointer()
        .hover(move |style| style.bg(hover))
        .on_click(cx.listener(move |this, event, window, cx| on_click(this, event, window, cx)))
        .into_any_element()
}

/// Card container with the shell's border and padding.
pub fn card() -> Div {
    div()
        .flex()
        .flex_col()
        .gap(px(14.))
        .p(px(20.))
        .rounded(px(theme::RADIUS))
        .bg(theme::surface())
        .border_1()
        .border_color(theme::border())
}

pub fn heading(text: impl Into<SharedString>) -> impl IntoElement {
    div().text_size(px(16.)).font_weight(FontWeight::SEMIBOLD).text_color(theme::text()).child(text.into())
}

pub fn label(text: impl Into<SharedString>) -> impl IntoElement {
    div().text_size(px(11.)).font_weight(FontWeight::SEMIBOLD).text_color(theme::muted()).child(text.into())
}

pub fn caption(text: impl Into<SharedString>) -> impl IntoElement {
    div().text_size(px(12.)).text_color(theme::muted()).child(text.into())
}

/// Status dot: green when online/connected, amber while negotiating.
pub fn dot(color: gpui::Rgba) -> impl IntoElement {
    div().size(px(8.)).rounded_full().bg(color)
}

/// Small rounded tag such as "P2P QUIC" or "Yalnızca izleme".
pub fn pill(text: impl Into<SharedString>, color: gpui::Rgba) -> impl IntoElement {
    div()
        .px(px(8.))
        .py(px(2.))
        .rounded_full()
        .bg(color)
        .text_size(px(11.))
        .text_color(theme::pill_text())
        .child(text.into())
}

pub fn mono_text(text: impl Into<SharedString>, size: f32) -> impl IntoElement {
    div().font_family(theme::MONO).text_size(px(size)).text_color(theme::text()).child(text.into())
}
