//! The shell window: host controls, connect form, recent hosts and the remote
//! stage. Every value shown comes from the agent over IPC; nothing here invents
//! session state.

use futures::StreamExt;
use gpui::{Context, Entity, Focusable as _, IntoElement, Render, Window, div, prelude::*, px};
use remoti_core::ipc::SessionState;
use serde_json::json;

use crate::agent::{self, AgentMessage, AgentProcess};
use crate::protocol::AgentEvent;
use crate::settings::{self, Settings};
use crate::state::{self, AppError, AppState, SessionInfo};
use crate::theme;
use crate::ui::{self, ButtonKind, TextField};

pub struct FrekApp {
    state: AppState,
    agent: Option<AgentProcess>,
    agent_generation: u64,
    peer: Entity<TextField>,
    password: Entity<TextField>,
    server: Entity<TextField>,
    signaling_url: String,
    show_server: bool,
    server_notice: Option<(bool, String)>,
    connect_error: Option<String>,
}

impl FrekApp {
    pub fn new(window: &mut Window, cx: &mut Context<Self>) -> Self {
        let settings = settings::load_settings(&settings::settings_path());
        let signaling_url = settings.signaling_url.clone().unwrap_or_else(settings::default_signaling_url);
        let recent = settings::load_recent_hosts(&settings::recent_hosts_path());
        let peer = cx.new(|cx| TextField::new("peer-input", "123 456 789", cx).digits_only(true).max_chars(9));
        let password = cx.new(|cx| TextField::new("password-input", "Tek kullanımlık şifre", cx).masked(true));
        let server = cx.new(|cx| TextField::new("server-input", "wss://signal.remoti.app/ws", cx).mono(true));

        let mut app = Self {
            state: AppState::new(recent),
            agent: None,
            agent_generation: 0,
            peer,
            password,
            server,
            signaling_url,
            show_server: false,
            server_notice: None,
            connect_error: None,
        };
        app.launch_agent(cx);
        let peer_focus = app.peer.focus_handle(cx);
        window.focus(&peer_focus, cx);
        app
    }

    fn launch_agent(&mut self, cx: &mut Context<Self>) {
        self.agent_generation += 1;
        let generation = self.agent_generation;
        match agent::start(&self.signaling_url) {
            Ok((process, mut events)) => {
                self.agent = Some(process);
                cx.spawn(async move |this, cx| {
                    while let Some(message) = events.next().await {
                        let updated = this.update(cx, |this, cx| this.on_agent_message(generation, message, cx));
                        if updated.is_err() {
                            break;
                        }
                    }
                })
                .detach();
            }
            Err(error) => {
                self.state.error = Some(AppError { code: "agent".into(), message: error });
            }
        }
    }

    fn restart_agent(&mut self, cx: &mut Context<Self>) {
        // Dropping the process closes the agent's stdin, which is how it learns
        // the shell is gone.
        self.agent = None;
        let recent = std::mem::take(&mut self.state.recent);
        self.state = AppState::new(recent);
        self.launch_agent(cx);
        cx.notify();
    }

    fn on_agent_message(&mut self, generation: u64, message: AgentMessage, cx: &mut Context<Self>) {
        if generation != self.agent_generation {
            return;
        }
        match message {
            AgentMessage::Event(event) => {
                let ready = matches!(event, AgentEvent::Ready { .. });
                let remember = matches!(event, AgentEvent::Session { .. });
                self.state.apply(event);
                if ready {
                    // Ask for the macOS permission state as soon as the agent is up.
                    self.send(json!({ "type": "permissions.check" }));
                }
                if remember {
                    settings::save_recent_hosts_default(&self.state.recent);
                }
            }
            AgentMessage::StreamClosed => {}
            AgentMessage::Exited(code) => {
                self.agent = None;
                let message = match code {
                    Some(code) => format!("Frek Remote ajanı durdu (çıkış kodu {code})."),
                    None => "Frek Remote ajanı durdu.".to_owned(),
                };
                self.state.agent_exited(message);
            }
        }
        cx.notify();
    }

    fn send(&self, command: serde_json::Value) {
        match &self.agent {
            Some(agent) => agent.send(command),
            None => tracing::warn!("no agent running; command dropped"),
        }
    }

    fn toggle_hosting(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        if self.state.hosting {
            self.send(json!({ "type": "host.stop" }));
        } else {
            let allow_control = self.state.allow_control;
            self.send(json!({ "type": "host.start", "allowControl": allow_control }));
        }
        cx.notify();
    }

    fn rotate_password(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.send(json!({ "type": "host.rotatePassword" }));
        cx.notify();
    }

    fn toggle_allow_control(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.state.allow_control = !self.state.allow_control;
        let allowed = self.state.allow_control;
        if self.state.hosting {
            self.send(json!({ "type": "host.setControl", "allowed": allowed }));
        }
        cx.notify();
    }

    fn connect(&mut self, _: &gpui::ClickEvent, window: &mut Window, cx: &mut Context<Self>) {
        let peer: String = self.peer.read(cx).text().chars().filter(char::is_ascii_digit).collect();
        let secret = self.password.read(cx).text().trim().to_owned();
        if peer.len() != 9 {
            self.connect_error = Some("Ortak kimlik 9 haneli olmalı.".into());
            let handle = self.peer.focus_handle(cx);
            window.focus(&handle, cx);
            cx.notify();
            return;
        }
        if secret.is_empty() {
            self.connect_error = Some("Şifre gerekli.".into());
            let handle = self.password.focus_handle(cx);
            window.focus(&handle, cx);
            cx.notify();
            return;
        }
        if !self.state.online {
            self.connect_error = Some("Sunucuya henüz bağlanılmadı; birkaç saniye sonra deneyin.".into());
            cx.notify();
            return;
        }
        self.connect_error = None;
        // The one-time password is never kept longer than the command needs it.
        self.password.update(cx, |field, cx| field.clear(cx));
        self.send(json!({
            "type": "viewer.connect",
            "deviceId": peer,
            "password": secret,
            "codecs": [remoti_proto::peer::VideoCodec::H264],
        }));
        cx.notify();
    }

    fn disconnect(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.send(json!({ "type": "viewer.disconnect" }));
        cx.notify();
    }

    fn use_recent(&mut self, device_id: String, window: &mut Window, cx: &mut Context<Self>) {
        self.peer.update(cx, |field, cx| field.set_text(&device_id, cx));
        let handle = self.peer.focus_handle(cx);
        window.focus(&handle, cx);
        cx.notify();
    }

    fn forget_recent(&mut self, device_id: &str, cx: &mut Context<Self>) {
        self.state.forget_host(device_id);
        settings::save_recent_hosts_default(&self.state.recent);
        cx.notify();
    }

    fn toggle_server_panel(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.show_server = !self.show_server;
        if self.show_server {
            let current = self.signaling_url.clone();
            self.server.update(cx, |field, cx| field.set_text(&current, cx));
            self.server_notice = None;
        }
        cx.notify();
    }

    fn save_server(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let input = self.server.read(cx).text().trim().to_owned();
        match settings::normalize_signaling_url(&input) {
            Ok(url) => {
                let stored = (url != settings::default_signaling_url()).then(|| url.clone());
                let file = settings::settings_path();
                if let Err(error) = settings::save_settings(&file, &Settings { signaling_url: stored }) {
                    self.server_notice = Some((true, format!("Kaydedilemedi: {error}")));
                    cx.notify();
                    return;
                }
                self.signaling_url = url.clone();
                self.server_notice = Some((false, format!("Kaydedildi. Sunucu: {url}")));
                self.restart_agent(cx);
            }
            Err(error) => self.server_notice = Some((true, error)),
        }
        cx.notify();
    }

    fn reset_server(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let file = settings::settings_path();
        if let Err(error) = settings::save_settings(&file, &Settings::default()) {
            self.server_notice = Some((true, format!("Kaydedilemedi: {error}")));
            cx.notify();
            return;
        }
        self.signaling_url = settings::default_signaling_url();
        self.server_notice = Some((false, "Varsayılan sunucuya dönüldü.".into()));
        self.restart_agent(cx);
    }

    fn request_permissions(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.send(json!({ "type": "permissions.request" }));
        cx.notify();
    }

    fn dismiss_error(&mut self, _: &gpui::ClickEvent, _window: &mut Window, cx: &mut Context<Self>) {
        self.state.error = None;
        cx.notify();
    }

    fn status(&self) -> (&'static str, gpui::Rgba) {
        if self.state.online {
            ("Çevrimiçi", theme::ok())
        } else if self.state.agent_ready {
            ("Sunucuya bağlanılıyor…", theme::warn())
        } else {
            ("Başlatılıyor…", theme::muted())
        }
    }

    fn topbar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let (label, color) = self.status();
        div()
            .flex()
            .items_center()
            .justify_between()
            .h(px(56.))
            .px(px(22.))
            .bg(theme::surface())
            .border_b_1()
            .border_color(theme::border())
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .child(
                        div()
                            .text_size(px(16.))
                            .font_weight(gpui::FontWeight::BOLD)
                            .text_color(theme::text())
                            .child("Frek Remote"),
                    )
                    .child(ui::caption("GPUI")),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(14.))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(8.))
                            .text_size(px(13.))
                            .text_color(theme::muted())
                            .child(ui::dot(color))
                            .child(label),
                    )
                    .when(!self.state.viewer_active(), |this| {
                        this.child(ui::button(
                            cx,
                            "server",
                            "Sunucu",
                            ButtonKind::Ghost,
                            true,
                            Self::toggle_server_panel,
                        ))
                    }),
            )
    }

    fn sidebar(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .flex()
            .flex_col()
            .gap(px(16.))
            .w(px(342.))
            .flex_shrink_0()
            .h_full()
            .p(px(18.))
            .bg(theme::surface())
            .border_r_1()
            .border_color(theme::border())
            .child(self.host_card(cx))
            .child(self.recent_card(cx))
    }

    fn host_card(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let state = &self.state;
        let identity = state::format_device_id(state.device_id.as_deref());
        let session = state.hosting_session().cloned();
        let mut card = ui::card()
            .child(ui::heading("Bu cihaza erişim"))
            .child(ui::caption("Kimliği ve tek kullanımlık şifreyi paylaştığınız kişi bu ekranı görebilir."));

        if state.hosting {
            card = card.child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    .p(px(14.))
                    .rounded(px(10.))
                    .bg(theme::surface_2())
                    .child(ui::label("Kimlik"))
                    .child(ui::mono_text(identity, 22.))
                    .child(ui::label("Şifre"))
                    .child(ui::mono_text(state.password.clone().unwrap_or_else(|| "—".into()), 22.)),
            );
            card = card.child(
                div()
                    .flex()
                    .gap(px(8.))
                    .child(ui::button(cx, "rotate", "Yeni şifre", ButtonKind::Ghost, true, Self::rotate_password))
                    .child(ui::button(
                        cx,
                        "stop-host",
                        "Erişimi kapat",
                        ButtonKind::Danger,
                        true,
                        Self::toggle_hosting,
                    )),
            );
        } else {
            card = card.child(ui::button(
                cx,
                "start-host",
                "Erişime aç",
                ButtonKind::Primary,
                state.agent_ready,
                Self::toggle_hosting,
            ));
        }

        let checked = state.allow_control;
        card = card.child(
            div()
                .id("allow-control")
                .flex()
                .items_center()
                .gap(px(10.))
                .cursor_pointer()
                .on_click(cx.listener(Self::toggle_allow_control))
                .child(
                    div()
                        .size(px(16.))
                        .rounded(px(4.))
                        .border_1()
                        .border_color(if checked { theme::accent() } else { theme::border() })
                        .bg(if checked { theme::accent() } else { theme::surface_2() })
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_size(px(11.))
                        .text_color(gpui::white())
                        .child(if checked { "✓" } else { "" }),
                )
                .child(
                    div()
                        .text_size(px(12.))
                        .text_color(theme::muted())
                        .child("Uzaktan fare ve klavye kontrolüne izin ver"),
                ),
        );

        if let Some(session) = session {
            card = card.child(self.session_banner(&session, state.host_stats.as_ref()));
        }
        card
    }

    fn session_banner(&self, session: &SessionInfo, stats: Option<&state::Stats>) -> impl IntoElement {
        let (dot, text) = match session.state {
            SessionState::Connected => (theme::ok(), "Bağlı"),
            SessionState::Connecting => (theme::warn(), "Bağlanılıyor"),
            SessionState::Reconnecting => (theme::warn(), "Yeniden bağlanıyor"),
            SessionState::Ended => (theme::muted(), "Sonlandı"),
        };
        let peer = state::format_device_id(session.peer.as_deref());
        let transport = state::link_label(session.transport);
        let detail =
            stats.map(|s| format!("{} · {} fps · {} ms", state::format_bitrate(s.bitrate_bps), s.fps, s.rtt_ms));
        div()
            .flex()
            .items_center()
            .gap(px(10.))
            .p(px(12.))
            .rounded(px(10.))
            .bg(theme::surface_2())
            .child(ui::dot(dot))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(12.))
                    .text_color(theme::text())
                    .child(format!("{text}:"))
                    .child(ui::mono_text(peer, 12.)),
            )
            .when(!transport.is_empty(), |this| this.child(ui::pill(transport, theme::pill())))
            .when_some(detail, |this, detail| this.child(ui::caption(detail)))
    }

    fn recent_card(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        let mut card = ui::card().child(ui::heading("Son cihazlar"));
        if self.state.recent.is_empty() {
            card = card.child(ui::caption("Henüz bir cihaza bağlanmadınız. Bağlandığınız cihazlar burada listelenir."));
            return card;
        }
        let rows: Vec<_> = self
            .state
            .recent
            .iter()
            .map(|host| {
                let device_id = host.device_id.clone();
                let id_for_use = device_id.clone();
                let id_for_forget = device_id.clone();
                let last = host.last_state.map(state::state_label).unwrap_or("Bilinmiyor");
                let (color, filled) = match host.last_state {
                    Some(SessionState::Connected) => (theme::ok(), true),
                    Some(SessionState::Connecting) | Some(SessionState::Reconnecting) => (theme::warn(), true),
                    Some(SessionState::Ended) => (theme::muted(), false),
                    None => (theme::muted(), false),
                };
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(ui::dot(if filled { color } else { theme::border() }))
                    .child(ui::mono_text(state::format_device_id(Some(&device_id)), 13.))
                    .child(ui::caption(last))
                    .child(div().flex_1())
                    .child(ui::button(
                        cx,
                        "use-recent",
                        "Kullan",
                        ButtonKind::Subtle,
                        true,
                        move |this: &mut Self, _event, window, cx| this.use_recent(id_for_use.clone(), window, cx),
                    ))
                    .child(ui::button(
                        cx,
                        "forget-recent",
                        "Kaldır",
                        ButtonKind::Ghost,
                        true,
                        move |this: &mut Self, _event, _window, cx| this.forget_recent(&id_for_forget, cx),
                    ))
            })
            .collect();
        card.children(rows.into_iter().map(|row| div().flex().flex_col().gap(px(6.)).child(row)))
    }

    fn main_area(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        let viewing = self.state.viewer_active();
        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_w(px(0.))
            .h_full()
            .gap(px(14.))
            .p(px(18.))
            .child(self.remote_toolbar(cx))
            .when(!viewing, |this| {
                this.when(self.show_server, |this| this.child(self.server_card(cx))).child(self.connect_card(cx))
            })
            .child(self.remote_stage())
    }

    fn server_card(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        let default = settings::default_signaling_url();
        let notice = self.server_notice.clone();
        ui::card()
            .child(ui::heading("Sunucu adresi"))
            .child(ui::caption(
                "Bağlanacak iki cihaz da aynı sunucuyu kullanmalı. Değiştirmek açık oturumları kapatır.",
            ))
            .child(ui::label("Signaling sunucusu"))
            .child(self.server.clone())
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(ui::button(cx, "save-server", "Kaydet", ButtonKind::Primary, true, Self::save_server))
                    .child(ui::button(
                        cx,
                        "default-server",
                        "Varsayılana dön",
                        ButtonKind::Ghost,
                        true,
                        Self::reset_server,
                    ))
                    .child(div().flex_1())
                    .child(ui::caption(format!("Varsayılan: {default}"))),
            )
            .when_some(self.agent_build(), |this, build| this.child(ui::caption(build)))
            .when_some(notice, |this, (is_error, text)| {
                this.child(
                    div()
                        .text_size(px(12.))
                        .text_color(if is_error { theme::danger() } else { theme::ok() })
                        .child(text),
                )
            })
    }

    fn agent_build(&self) -> Option<String> {
        let version = self.state.agent_version.clone()?;
        match self.state.agent_platform.clone() {
            Some(platform) => Some(format!("Aracı {version} · {platform}")),
            None => Some(format!("Aracı {version}")),
        }
    }

    fn connect_card(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        let busy = matches!(
            self.state.viewer_session.as_ref().map(|s| s.state),
            Some(SessionState::Connecting) | Some(SessionState::Reconnecting)
        );
        let ended_reason = self.state.viewer_session.as_ref().and_then(|s| s.reason.clone());
        let error = self.connect_error.clone().or(ended_reason);
        let online = self.state.online;

        ui::card()
            .child(ui::heading("Uzak cihaza bağlan"))
            .child(ui::caption("Bağlantı uçtan uca şifrelenir; sunucu görüntüyü veya girdiyi göremez."))
            .child(
                div()
                    .flex()
                    .items_end()
                    .gap(px(12.))
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(6.))
                            .flex_1()
                            .child(ui::label("Ortak kimlik"))
                            .child(self.peer.clone()),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(6.))
                            .flex_1()
                            .child(ui::label("Şifre"))
                            .child(self.password.clone()),
                    )
                    .child(div().pb(px(1.)).child(ui::button(
                        cx,
                        "connect",
                        if busy { "Bağlanıyor…" } else { "Bağlan" },
                        ButtonKind::Primary,
                        online && !busy,
                        Self::connect,
                    ))),
            )
            .when_some(error, |this, error| {
                this.child(div().text_size(px(12.)).text_color(theme::danger()).child(error))
            })
    }

    fn remote_toolbar(&mut self, cx: &mut Context<Self>) -> impl IntoElement {
        let state = &self.state;
        let session = state.viewer_session.clone();
        let viewing = state.viewer_active();
        let peer = session.as_ref().map(|s| state::format_device_id(s.peer.as_deref()));
        let transport = session.as_ref().map(|s| state::link_label(s.transport)).unwrap_or_default();
        let stats = state
            .viewer_stats
            .map(|s| format!("{} · {} fps · {} ms", state::format_bitrate(s.bitrate_bps), s.fps, s.rtt_ms));
        let watching_only = !state.remote_control_allowed;

        div()
            .flex()
            .items_center()
            .gap(px(10.))
            .h(px(34.))
            .when_some(peer, |this, peer| {
                this.child(ui::mono_text(peer, 14.))
                    .when(!transport.is_empty(), |this| this.child(ui::pill(transport, theme::pill())))
                    .when(watching_only, |this| this.child(ui::pill("Yalnızca izleme", theme::pill())))
                    .when_some(stats, |this, stats| this.child(ui::caption(stats)))
            })
            .when(!viewing, |this| {
                this.child(ui::caption(match &state.offline_reason {
                    Some(reason) => format!("Sunucu bağlantısı yok: {reason}"),
                    None => "Hazır".to_owned(),
                }))
            })
            .child(div().flex_1())
            .when(viewing, |this| {
                this.child(ui::button(cx, "disconnect", "Bağlantıyı kes", ButtonKind::Danger, true, Self::disconnect))
            })
    }

    fn remote_stage(&mut self) -> impl IntoElement {
        let state = &self.state;
        let session = state.viewer_session.clone();
        let frames = self.agent.as_ref().map(AgentProcess::frames_received).unwrap_or_default();
        let latest = self.agent.as_ref().and_then(AgentProcess::latest_frame);
        let video = state.video.clone();
        let state_label = session.as_ref().map(|s| s.state);

        let overlay: Option<(String, gpui::Rgba)> = match state_label {
            Some(SessionState::Connecting) => Some(("Bağlanılıyor…".to_owned(), theme::warn())),
            Some(SessionState::Reconnecting) => {
                let reason = session.as_ref().and_then(|s| s.reason.clone()).unwrap_or_default();
                Some((format!("Yeniden bağlanıyor… {reason}"), theme::warn()))
            }
            Some(SessionState::Ended) => {
                let reason = session.as_ref().and_then(|s| s.reason.clone()).unwrap_or_default();
                Some((format!("Bağlantı sona erdi. {reason}"), theme::danger()))
            }
            _ => None,
        };

        let detail = match (&video, latest) {
            (Some(video), Some(frame)) => format!(
                "{} · {}×{} @ {} fps · son kare #{} · {frames} kare alındı",
                video.codec, video.width, video.height, video.fps, frame.seq
            ),
            (Some(video), None) => {
                format!("{} · {}×{} @ {} fps · akış bekleniyor", video.codec, video.width, video.height, video.fps)
            }
            (None, Some(frame)) => {
                let kind = if frame.keyframe { " anahtar kare" } else { "" };
                format!("{frames} kare alındı · son kare #{}{kind}", frame.seq)
            }
            (None, None) => "Görüntü akışı bağlanınca başlar".to_owned(),
        };

        div()
            .flex()
            .flex_col()
            .flex_1()
            .min_h(px(160.))
            .rounded(px(theme::RADIUS))
            .bg(theme::surface())
            .border_1()
            .border_color(theme::border())
            .overflow_hidden()
            .justify_center()
            .items_center()
            .gap(px(10.))
            .child(
                div()
                    .text_size(px(15.))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(theme::text())
                    .child("Uzak ekran burada görünecek"),
            )
            .child(ui::caption(detail))
            .child(ui::caption("Framebuffer çözme bir sonraki birimde: kareler şimdilik sayılıp bırakılıyor."))
            .when_some(overlay, |this, (text, color)| {
                this.child(div().mt(px(6.)).text_size(px(13.)).text_color(color).child(text))
            })
    }

    fn permissions_bar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let missing = match self.state.permissions {
            Some([screen, input]) => {
                let mut parts = Vec::new();
                if !screen {
                    parts.push("Ekran Kaydı");
                }
                if !input {
                    parts.push("Erişilebilirlik");
                }
                parts.join(" ve ")
            }
            None => String::new(),
        };
        div()
            .flex()
            .items_center()
            .justify_between()
            .gap(px(12.))
            .px(px(18.))
            .py(px(10.))
            .bg(theme::surface_2())
            .border_b_1()
            .border_color(theme::border())
            .child(
                div()
                    .text_size(px(12.))
                    .text_color(theme::warn())
                    .child(format!("Ekranınızı paylaşmak için macOS izni gerekli: {missing}")),
            )
            .child(ui::button(
                cx,
                "request-permissions",
                "İzin iste",
                ButtonKind::Ghost,
                true,
                Self::request_permissions,
            ))
    }

    fn error_bar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let message = self.state.error.as_ref().map(|e| e.message.clone()).unwrap_or_default();
        div()
            .flex()
            .items_center()
            .justify_between()
            .gap(px(12.))
            .px(px(18.))
            .py(px(10.))
            .bg(theme::surface_2())
            .border_b_1()
            .border_color(theme::border())
            .child(div().text_size(px(12.)).text_color(theme::danger()).child(message))
            .child(ui::button(cx, "dismiss-error", "Kapat", ButtonKind::Ghost, true, Self::dismiss_error))
    }
}

impl Render for FrekApp {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let has_error = self.state.error.is_some();
        let needs_permissions =
            cfg!(target_os = "macos") && self.state.permissions.is_some_and(|[screen, input]| !screen || !input);
        div()
            .flex()
            .flex_col()
            .size_full()
            .bg(theme::bg())
            .text_color(theme::text())
            .font_family("Helvetica Neue")
            .child(self.topbar(cx))
            .when(needs_permissions, |this| this.child(self.permissions_bar(cx)))
            .when(has_error, |this| this.child(self.error_bar(cx)))
            .child(div().flex().flex_1().min_h(px(0.)).child(self.sidebar(cx)).child(self.main_area(cx)))
    }
}
