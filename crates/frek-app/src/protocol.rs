//! Wire adapter for `remoti-agent`'s stdio IPC.
//!
//! The agent already speaks a framed protocol implemented in
//! `remoti_core::ipc`: `len: u32 LE (kind + payload) || kind: u8 || payload`,
//! where kind `0x01` carries a JSON `UiEvent` and kind `0x02` a video access
//! unit. Session modelling stays with the core: [`SessionRole`],
//! [`SessionState`] and [`LinkKind`] below are the core's own types, and
//! commands are encoded in the core's camelCase `UiCommand` shape.
//!
//! What is mirrored here is only the *event* half of the JSON, because the core
//! derives `Serialize` for `UiEvent` (the agent produces it) but not
//! `Deserialize` (nothing consumed it until now). This file is the Rust
//! counterpart of `apps/desktop/shared/protocol.ts`; the report for this unit
//! describes the derive that would delete it.

use remoti_core::ipc::{KIND_JSON, KIND_VIDEO, SessionRole, SessionState};
use remoti_core::transport::LinkKind;
use serde_json::Value;

/// One decoded inbound frame from the agent.
#[derive(Debug, Clone)]
pub enum Inbound {
    Event(AgentEvent),
    /// Header of a video access unit. The payload is dropped on the floor for
    /// now: decoding arrives with the framebuffer unit.
    Video(VideoFrame),
}

/// The parts of a video access unit header the shell uses before decoding
/// exists; the decoder unit widens this with the payload itself.
#[derive(Debug, Clone)]
pub struct VideoFrame {
    pub seq: u32,
    pub keyframe: bool,
}

/// Inbound event, mirroring `remoti_core::ipc::UiEvent`.
#[derive(Debug, Clone)]
pub enum AgentEvent {
    Ready {
        version: String,
        platform: String,
    },
    Signaling {
        connected: bool,
        device_id: Option<String>,
        reason: Option<String>,
    },
    HostReady {
        device_id: String,
        password: String,
    },
    HostStopped,
    Session {
        role: SessionRole,
        state: SessionState,
        peer: Option<String>,
        transport: Option<LinkKind>,
        reason: Option<String>,
    },
    VideoConfig {
        codec: String,
        width: u32,
        height: u32,
        fps: u16,
    },
    Control {
        allowed: bool,
    },
    Stats {
        role: SessionRole,
        bitrate_bps: u32,
        fps: u16,
        rtt_ms: u32,
        loss: f32,
        transport: LinkKind,
    },
    Permissions {
        screen: bool,
        input: bool,
    },
    Error {
        code: String,
        message: String,
    },
}

/// Length-prefixed frame carrying one JSON command for the agent.
pub fn command_frame(command: &Value) -> Vec<u8> {
    let body = serde_json::to_vec(command).unwrap_or_default();
    let mut frame = Vec::with_capacity(body.len() + 5);
    frame.extend_from_slice(&((body.len() + 1) as u32).to_le_bytes());
    frame.push(KIND_JSON);
    frame.extend_from_slice(&body);
    frame
}

/// Decodes a frame body that the agent sent (`kind` already split off).
pub fn parse_frame(kind: u8, payload: &[u8]) -> Result<Option<Inbound>, String> {
    match kind {
        KIND_JSON => parse_event(payload).map(|event| Some(Inbound::Event(event))),
        KIND_VIDEO => {
            if payload.len() < 16 {
                return Err(format!("video frame of {} bytes is shorter than its header", payload.len()));
            }
            let mut seq = [0u8; 4];
            seq.copy_from_slice(&payload[8..12]);
            Ok(Some(Inbound::Video(VideoFrame { seq: u32::from_le_bytes(seq), keyframe: payload[12] & 1 == 1 })))
        }
        other => Err(format!("unknown ipc frame kind {other}")),
    }
}

fn parse_event(payload: &[u8]) -> Result<AgentEvent, String> {
    let value: Value = serde_json::from_slice(payload).map_err(|e| format!("invalid event json: {e}"))?;
    let kind = value.get("type").and_then(Value::as_str).unwrap_or_default();
    let event = match kind {
        "ready" => AgentEvent::Ready { version: text(&value, "version"), platform: text(&value, "platform") },
        "signaling" => AgentEvent::Signaling {
            connected: flag(&value, "connected"),
            device_id: optional_text(&value, "deviceId"),
            reason: optional_text(&value, "reason"),
        },
        "host.ready" => {
            AgentEvent::HostReady { device_id: text(&value, "deviceId"), password: text(&value, "password") }
        }
        "host.stopped" => AgentEvent::HostStopped,
        "session" => AgentEvent::Session {
            role: match value.get("role").and_then(Value::as_str) {
                Some("host") => SessionRole::Host,
                Some("viewer") => SessionRole::Viewer,
                other => return Err(format!("unknown session role {other:?}")),
            },
            state: match value.get("state").and_then(Value::as_str) {
                Some("connecting") => SessionState::Connecting,
                Some("connected") => SessionState::Connected,
                Some("reconnecting") => SessionState::Reconnecting,
                Some("ended") => SessionState::Ended,
                other => return Err(format!("unknown session state {other:?}")),
            },
            peer: optional_text(&value, "peer"),
            transport: value.get("transport").and_then(Value::as_str).map(|t| match t {
                "relay" => LinkKind::Relay,
                _ => LinkKind::Quic,
            }),
            reason: optional_text(&value, "reason"),
        },
        "video.config" => AgentEvent::VideoConfig {
            codec: text(&value, "codec"),
            width: number(&value, "width") as u32,
            height: number(&value, "height") as u32,
            fps: number(&value, "fps") as u16,
        },
        "control" => AgentEvent::Control { allowed: flag(&value, "allowed") },
        "stats" => AgentEvent::Stats {
            role: match value.get("role").and_then(Value::as_str) {
                Some("host") => SessionRole::Host,
                Some("viewer") => SessionRole::Viewer,
                other => return Err(format!("unknown stats role {other:?}")),
            },
            bitrate_bps: number(&value, "bitrateBps") as u32,
            fps: number(&value, "fps") as u16,
            rtt_ms: number(&value, "rttMs") as u32,
            loss: value.get("loss").and_then(Value::as_f64).unwrap_or(0.0) as f32,
            transport: match value.get("transport").and_then(Value::as_str) {
                Some("relay") => LinkKind::Relay,
                _ => LinkKind::Quic,
            },
        },
        "permissions" => AgentEvent::Permissions { screen: flag(&value, "screen"), input: flag(&value, "input") },
        "error" => AgentEvent::Error { code: text(&value, "code"), message: text(&value, "message") },
        other => return Err(format!("unknown event type {other:?}")),
    };
    Ok(event)
}

fn text(value: &Value, key: &str) -> String {
    value.get(key).and_then(Value::as_str).unwrap_or_default().to_owned()
}

fn optional_text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_owned)
}

fn number(value: &Value, key: &str) -> f64 {
    value.get(key).and_then(Value::as_f64).unwrap_or(0.0)
}

fn flag(value: &Value, key: &str) -> bool {
    value.get(key).and_then(Value::as_bool).unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_ready_and_session_events() {
        let ready = parse_frame(KIND_JSON, br#"{"type":"ready","version":"0.1.0","platform":"macos"}"#)
            .expect("valid")
            .expect("event");
        assert!(matches!(ready, Inbound::Event(AgentEvent::Ready { .. })));

        let session = parse_frame(
            KIND_JSON,
            br#"{"type":"session","role":"viewer","state":"connected","peer":"123456789","transport":"relay"}"#,
        )
        .expect("valid")
        .expect("event");
        match session {
            Inbound::Event(AgentEvent::Session { role, state, transport, peer, .. }) => {
                assert_eq!(role, SessionRole::Viewer);
                assert_eq!(state, SessionState::Connected);
                assert_eq!(transport, Some(LinkKind::Relay));
                assert_eq!(peer.as_deref(), Some("123456789"));
            }
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn decodes_video_header_and_rejects_garbage() {
        let mut payload = vec![0u8; 16 + 4];
        payload[0..8].copy_from_slice(&7u64.to_le_bytes());
        payload[8..12].copy_from_slice(&9u32.to_le_bytes());
        payload[12] = 1;
        match parse_frame(KIND_VIDEO, &payload).expect("valid").expect("frame") {
            Inbound::Video(frame) => {
                assert_eq!((frame.seq, frame.keyframe), (9, true));
            }
            other => panic!("unexpected {other:?}"),
        }
        assert!(parse_frame(KIND_VIDEO, &[0, 1]).is_err());
        assert!(parse_frame(0x7f, b"{}").is_err());
    }

    #[test]
    fn encodes_commands_with_the_core_frame_layout() {
        let frame = command_frame(&serde_json::json!({ "type": "host.stop" }));
        let len = u32::from_le_bytes(frame[0..4].try_into().expect("len")) as usize;
        assert_eq!(frame.len(), 4 + len);
        assert_eq!(frame[4], KIND_JSON);
        let body: Value = serde_json::from_slice(&frame[5..]).expect("json");
        assert_eq!(body["type"], "host.stop");
    }
}
