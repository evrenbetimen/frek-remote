//! UI state: the same event-driven reducer the React build runs, expressed over
//! the core's session types (`SessionRole`, `SessionState`, `LinkKind`).

use remoti_core::ipc::{SessionRole, SessionState};
use remoti_core::transport::LinkKind;

use crate::protocol::AgentEvent;

#[derive(Debug, Clone, PartialEq)]
pub struct SessionInfo {
    pub state: SessionState,
    pub peer: Option<String>,
    pub transport: Option<LinkKind>,
    pub reason: Option<String>,
}

impl SessionInfo {
    pub fn active(&self) -> bool {
        self.state != SessionState::Ended
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Stats {
    pub bitrate_bps: u32,
    pub fps: u16,
    pub rtt_ms: u32,
    pub loss: f32,
    pub transport: LinkKind,
}

#[derive(Debug, Clone, PartialEq)]
pub struct VideoConfig {
    pub codec: String,
    pub width: u32,
    pub height: u32,
    pub fps: u16,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AppError {
    pub code: String,
    pub message: String,
}

/// A host the user connected to before; the stand-in for a peer directory,
/// which neither signaling nor the core exposes yet.
#[derive(Debug, Clone, PartialEq)]
pub struct RecentHost {
    pub device_id: String,
    /// Last session state we saw, for a truthful label instead of a fake "online".
    pub last_state: Option<SessionState>,
}

#[derive(Debug, Default)]
pub struct AppState {
    pub agent_ready: bool,
    pub agent_version: Option<String>,
    pub agent_platform: Option<String>,
    pub online: bool,
    pub offline_reason: Option<String>,
    pub device_id: Option<String>,
    pub hosting: bool,
    pub password: Option<String>,
    pub allow_control: bool,
    pub host_session: Option<SessionInfo>,
    pub viewer_session: Option<SessionInfo>,
    pub host_stats: Option<Stats>,
    pub viewer_stats: Option<Stats>,
    pub video: Option<VideoConfig>,
    pub remote_control_allowed: bool,
    pub permissions: Option<[bool; 2]>,
    pub error: Option<AppError>,
    pub recent: Vec<RecentHost>,
}

impl AppState {
    pub fn new(recent: Vec<RecentHost>) -> Self {
        Self { allow_control: true, remote_control_allowed: true, recent, ..Default::default() }
    }

    pub fn viewer_active(&self) -> bool {
        self.viewer_session.as_ref().is_some_and(SessionInfo::active)
    }

    pub fn hosting_session(&self) -> Option<&SessionInfo> {
        self.host_session.as_ref().filter(|s| s.active())
    }

    pub fn apply(&mut self, event: AgentEvent) {
        match event {
            AgentEvent::Ready { version, platform } => {
                self.agent_ready = true;
                self.agent_version = Some(version);
                self.agent_platform = Some(platform);
            }
            AgentEvent::Signaling { connected, device_id, reason } => {
                self.online = connected;
                if device_id.is_some() {
                    self.device_id = device_id;
                }
                self.offline_reason = (!connected).then_some(reason).flatten();
            }
            AgentEvent::HostReady { device_id, password } => {
                self.hosting = true;
                self.device_id = Some(device_id);
                self.password = Some(password);
            }
            AgentEvent::HostStopped => {
                self.hosting = false;
                self.password = None;
                self.host_session = None;
                self.host_stats = None;
            }
            AgentEvent::Session { role, state, peer, transport, reason } => {
                let info = SessionInfo { state, peer: peer.clone(), transport, reason };
                match role {
                    SessionRole::Host => {
                        if state == SessionState::Ended {
                            self.host_stats = None;
                        }
                        self.host_session = Some(info);
                    }
                    SessionRole::Viewer => {
                        let ended = state == SessionState::Ended;
                        if ended {
                            self.viewer_stats = None;
                            self.video = None;
                        }
                        if let Some(peer) = peer {
                            self.remember_host(&peer, state);
                        }
                        self.viewer_session = Some(info);
                    }
                }
            }
            AgentEvent::VideoConfig { codec, width, height, fps } => {
                self.video = Some(VideoConfig { codec, width, height, fps });
            }
            AgentEvent::Control { allowed } => self.remote_control_allowed = allowed,
            AgentEvent::Stats { role, bitrate_bps, fps, rtt_ms, loss, transport } => {
                let stats = Stats { bitrate_bps, fps, rtt_ms, loss, transport };
                match role {
                    SessionRole::Host => self.host_stats = Some(stats),
                    SessionRole::Viewer => self.viewer_stats = Some(stats),
                }
            }
            AgentEvent::Permissions { screen, input } => self.permissions = Some([screen, input]),
            AgentEvent::Error { code, message } => self.error = Some(AppError { code, message }),
        }
    }

    /// Records a peer in the recent list, newest first, and mirrors its state so
    /// the sidebar never claims a host is reachable when it is not.
    pub fn remember_host(&mut self, device_id: &str, state: SessionState) {
        if let Some(existing) = self.recent.iter_mut().find(|h| h.device_id == device_id) {
            existing.last_state = Some(state);
            let entry = existing.clone();
            self.recent.retain(|h| h.device_id != device_id);
            self.recent.insert(0, entry);
        } else {
            self.recent.insert(0, RecentHost { device_id: device_id.to_owned(), last_state: Some(state) });
        }
        self.recent.truncate(8);
    }

    pub fn forget_host(&mut self, device_id: &str) {
        self.recent.retain(|h| h.device_id != device_id);
    }

    pub fn agent_exited(&mut self, message: String) {
        self.agent_ready = false;
        self.online = false;
        self.hosting = false;
        self.password = None;
        self.host_session = None;
        self.viewer_session = None;
        self.error = Some(AppError { code: "agent".into(), message });
    }
}

/// `123456789` → `123 456 789`, matching the pairing code people read aloud.
pub fn format_device_id(id: Option<&str>) -> String {
    match id {
        Some(id) if !id.is_empty() => {
            let digits: String = id.chars().filter(char::is_ascii_digit).collect();
            if digits.len() == 9 {
                format!("{} {} {}", &digits[0..3], &digits[3..6], &digits[6..9])
            } else {
                id.to_owned()
            }
        }
        _ => "--- --- ---".to_owned(),
    }
}

pub fn format_bitrate(bps: u32) -> String {
    if bps >= 1_000_000 { format!("{:.1} Mb/s", bps as f64 / 1_000_000.0) } else { format!("{} kb/s", bps / 1000) }
}

pub fn link_label(link: Option<LinkKind>) -> &'static str {
    match link {
        Some(LinkKind::Quic) => "P2P QUIC",
        Some(LinkKind::Relay) => "Relay (TCP)",
        None => "",
    }
}

pub fn state_label(state: SessionState) -> &'static str {
    match state {
        SessionState::Connecting => "Bağlanıyor",
        SessionState::Connected => "Bağlı",
        SessionState::Reconnecting => "Yeniden bağlanıyor",
        SessionState::Ended => "Sonlandı",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_events_move_state_and_recent_hosts() {
        let mut state = AppState::new(Vec::new());
        state.apply(AgentEvent::Signaling { connected: true, device_id: Some("111222333".into()), reason: None });
        assert!(state.online);
        assert_eq!(format_device_id(state.device_id.as_deref()), "111 222 333");

        state.apply(AgentEvent::Session {
            role: SessionRole::Viewer,
            state: SessionState::Connecting,
            peer: Some("987654321".into()),
            transport: None,
            reason: None,
        });
        assert!(state.viewer_active());
        assert_eq!(state.recent.len(), 1);
        assert_eq!(state.recent[0].last_state, Some(SessionState::Connecting));

        state.apply(AgentEvent::VideoConfig { codec: "avc1.42E033".into(), width: 1920, height: 1080, fps: 60 });
        state.apply(AgentEvent::Stats {
            role: SessionRole::Viewer,
            bitrate_bps: 4_200_000,
            fps: 60,
            rtt_ms: 24,
            loss: 0.01,
            transport: LinkKind::Relay,
        });
        assert_eq!(format_bitrate(4_200_000), "4.2 Mb/s");

        state.apply(AgentEvent::Session {
            role: SessionRole::Viewer,
            state: SessionState::Ended,
            peer: Some("987654321".into()),
            transport: Some(LinkKind::Relay),
            reason: Some("peer closed".into()),
        });
        assert!(!state.viewer_active());
        assert!(state.viewer_stats.is_none());
        assert!(state.video.is_none());
        assert_eq!(state.recent[0].last_state, Some(SessionState::Ended));
    }

    #[test]
    fn agent_exit_clears_session_state() {
        let mut state = AppState::new(Vec::new());
        state.apply(AgentEvent::HostReady { device_id: "1".into(), password: "2".into() });
        state.agent_exited("stopped".into());
        assert!(!state.hosting);
        assert_eq!(state.error.as_ref().map(|e| e.code.as_str()), Some("agent"));
    }
}
