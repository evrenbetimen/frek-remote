//! Single-line text input for the shell.
//!
//! Typed characters arrive as key events and Cmd/Ctrl+V pastes from the
//! clipboard; the cursor sits at the end of the value. Full text editing (IME
//! composition via `EntityInputHandler`, mid-line caret, selection) is its own
//! unit — see the parity plan in the report.

use gpui::{
    App, ClickEvent, Context, CursorStyle, FocusHandle, Focusable, KeyDownEvent, Render, SharedString, Window, div,
    prelude::*, px,
};

use crate::theme;

pub struct TextField {
    focus: gpui::FocusHandle,
    pub value: String,
    id: &'static str,
    placeholder: SharedString,
    masked: bool,
    digits_only: bool,
    max_chars: usize,
    mono: bool,
}

impl TextField {
    pub fn new(id: &'static str, placeholder: impl Into<SharedString>, cx: &mut Context<Self>) -> Self {
        Self {
            focus: cx.focus_handle(),
            value: String::new(),
            id,
            placeholder: placeholder.into(),
            masked: false,
            digits_only: false,
            max_chars: usize::MAX,
            mono: true,
        }
    }

    pub fn masked(mut self, masked: bool) -> Self {
        self.masked = masked;
        self
    }

    pub fn digits_only(mut self, digits_only: bool) -> Self {
        self.digits_only = digits_only;
        self
    }

    pub fn max_chars(mut self, max_chars: usize) -> Self {
        self.max_chars = max_chars;
        self
    }

    pub fn mono(mut self, mono: bool) -> Self {
        self.mono = mono;
        self
    }

    pub fn text(&self) -> &str {
        &self.value
    }

    pub fn set_text(&mut self, text: &str, cx: &mut Context<Self>) {
        self.value.clear();
        self.push(text);
        cx.notify();
    }

    pub fn clear(&mut self, cx: &mut Context<Self>) {
        self.value.clear();
        cx.notify();
    }

    fn push(&mut self, text: &str) {
        let cleaned: String = if self.digits_only {
            text.chars().filter(char::is_ascii_digit).collect()
        } else {
            text.chars().filter(|c| !c.is_control()).collect()
        };
        for ch in cleaned.chars() {
            if self.value.chars().count() >= self.max_chars {
                break;
            }
            self.value.push(ch);
        }
    }

    fn on_key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let keystroke = &event.keystroke;
        if keystroke.modifiers.platform || keystroke.modifiers.control {
            if keystroke.key == "v"
                && let Some(text) = cx.read_from_clipboard().and_then(|item| item.text())
            {
                self.push(&text);
                cx.notify();
            }
            return;
        }
        match keystroke.key.as_str() {
            "backspace" => {
                self.value.pop();
                cx.notify();
            }
            // Enter/Tab/Escape bubble to the window so the shell can act on them.
            "escape" | "enter" | "tab" | "delete" | "left" | "right" | "up" | "down" | "home" | "end" | "shift" => {}
            _ => {
                if let Some(ch) = keystroke.key_char.as_deref()
                    && !ch.is_empty()
                {
                    self.push(ch);
                    cx.notify();
                }
            }
        }
    }
}

impl Render for TextField {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let focused = self.focus.is_focused(window);
        let empty = self.value.is_empty();
        let display: SharedString = if empty {
            self.placeholder.clone()
        } else if self.masked {
            "•".repeat(self.value.chars().count()).into()
        } else {
            self.value.clone().into()
        };
        div()
            .id(self.id)
            .flex()
            .items_center()
            .h(px(38.))
            .px(px(12.))
            .rounded(px(8.))
            .bg(theme::surface_2())
            .border_1()
            .border_color(if focused { theme::accent() } else { theme::border() })
            .cursor(CursorStyle::IBeam)
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::on_key_down))
            .on_click(cx.listener(|this, _: &ClickEvent, window, cx| {
                window.focus(&this.focus, cx);
                cx.notify();
            }))
            .child(
                div()
                    .text_size(px(14.))
                    .text_color(if empty { theme::muted() } else { theme::text() })
                    .when(self.mono, |el| el.font_family(theme::MONO))
                    .child(display),
            )
    }
}

impl Focusable for TextField {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}
