//! End-to-end handshake payloads. These travel inside
//! [`crate::signaling::ClientMessage::Signal`] as opaque bytes; the signaling
//! server forwards them without being able to influence the derived keys
//! (see `core_engine::handshake` for the key schedule).

use std::net::SocketAddr;

use serde::{Deserialize, Serialize};

use crate::bytes::Bytes;
use crate::signaling::DeviceId;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CandidateKind {
    /// Address of a local interface.
    Host,
    /// Public address observed by a STUN server.
    ServerReflexive,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Candidate {
    pub addr: SocketAddr,
    pub kind: CandidateKind,
}

/// Address family of a candidate.
///
/// Derived from the address on the wire, but named here so grouping and
/// per-family transport policy are a protocol concept rather than something the
/// socket layer decides. A peer that speaks only IPv4 simply never sends `V6`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Family {
    V4,
    V6,
}

impl Family {
    pub fn of(addr: SocketAddr) -> Self {
        if addr.is_ipv4() { Family::V4 } else { Family::V6 }
    }
}

impl Candidate {
    pub fn family(&self) -> Family {
        Family::of(self.addr)
    }
}

/// Serialized as `h264` / `h265` / `av1` in JSON (UI); variant index in postcard.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VideoCodec {
    H264,
    H265,
    Av1,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capabilities {
    pub codecs: Vec<VideoCodec>,
    pub max_width: u32,
    pub max_height: u32,
    pub max_fps: u16,
    /// Whether this viewer understands audio records on the relay tunnel. An
    /// older viewer closes the whole tunnel on a channel tag it does not know,
    /// so a host must not send audio to it; absence means no, which keeps the
    /// field backward compatible in both directions.
    #[serde(default)]
    pub relay_audio: bool,
}

/// Viewer -> host.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Offer {
    pub protocol: u16,
    pub viewer: DeviceId,
    /// SPAKE2 message (side A) bound to the host's one-time password.
    pub spake: Bytes,
    /// Ephemeral X25519 public key.
    pub x25519: Bytes,
    /// Ephemeral ML-KEM-768 encapsulation key (FIPS 203) for the hybrid,
    /// post-quantum half of the key exchange.
    pub mlkem_ek: Bytes,
    pub candidates: Vec<Candidate>,
    pub capabilities: Capabilities,
}

/// Host -> viewer.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Answer {
    pub protocol: u16,
    /// SPAKE2 message (side B).
    pub spake: Bytes,
    /// Ephemeral X25519 public key.
    pub x25519: Bytes,
    /// ML-KEM-768 ciphertext encapsulated to the viewer's `mlkem_ek`.
    pub mlkem_ct: Bytes,
    pub candidates: Vec<Candidate>,
    /// SHA-256 of the host's ephemeral QUIC certificate (DER). Bound into the
    /// handshake transcript, so a forged certificate fails key confirmation.
    pub cert_sha256: Bytes,
    pub codec: VideoCodec,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RejectReason {
    Busy,
    Declined,
    VersionMismatch,
    RateLimited,
    /// Key confirmation failed: wrong one-time password.
    AuthFailed,
    /// The host cannot encode any codec the viewer can decode.
    NoCommonCodec,
    Internal,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum PeerSignal {
    Offer(Offer),
    Answer(Answer),
    Reject(RejectReason),
    /// Ends the session (either side).
    Bye,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn caps() -> Capabilities {
        Capabilities {
            codecs: vec![VideoCodec::H264],
            max_width: 1920,
            max_height: 1080,
            max_fps: 60,
            relay_audio: true,
        }
    }

    /// A viewer from before relay audio exists sends no such field: the host
    /// must read that as "no" rather than refusing the offer.
    #[test]
    fn an_offer_without_relay_audio_still_parses() {
        let json = serde_json::to_string(&caps()).expect("serialize");
        let without = json.replace(",\"relay_audio\":true", "");
        assert_ne!(without, json, "the field must be in the serialized form");
        let parsed: Capabilities = serde_json::from_str(&without).expect("an older offer must parse");
        assert!(!parsed.relay_audio, "absence means the viewer cannot take it");
    }

    #[test]
    fn relay_audio_survives_a_round_trip() {
        let json = serde_json::to_string(&caps()).expect("serialize");
        let parsed: Capabilities = serde_json::from_str(&json).expect("parse");
        assert_eq!(parsed, caps());
    }
}
