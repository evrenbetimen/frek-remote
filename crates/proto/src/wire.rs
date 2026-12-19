//! Peer-to-peer messages. Every message is postcard-encoded and then sealed in
//! an AES-256-GCM record before it touches any transport.

use serde::{Deserialize, Serialize};

use crate::bytes::Bytes;
use crate::input::InputEvent;
use crate::peer::VideoCodec;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoFrame {
    pub seq: u64,
    /// Capture timestamp in microseconds since session start (host clock).
    pub pts_us: u64,
    /// Wall-clock microseconds when this frame left the host. A peer reads it
    /// to measure one-way delay, which is the transport half of the latency
    /// budget; absent means the sender predates the field.
    #[serde(default)]
    pub sent_us: u64,
    pub keyframe: bool,
    /// One encoded access unit (Annex B for H.264).
    pub data: Bytes,
}

/// First record on a file stream: what is being sent and how big it is. The
/// receiver decides from this alone whether it will take the file.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileHeader {
    /// Transfer id, unique within the session; the same id appears in progress
    /// events and in [`WireMessage::FileCancel`].
    pub id: u64,
    /// Sanitised basename the receiver will write.
    pub name: String,
    pub size: u64,
}

/// One Opus packet. Audio rides its own QUIC stream, so a peer that predates
/// audio never subscribes to it and is unaffected.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AudioFrame {
    pub seq: u64,
    /// Capture timestamp in microseconds since session start (host clock), the
    /// same clock as [`VideoFrame::pts_us`].
    pub pts_us: u64,
    /// Opus packet (20 ms at 48 kHz).
    pub data: Bytes,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum WireMessage {
    /// First record on every transport: proves both sides derived the same
    /// keys from the same transcript.
    Confirm {
        tag: Bytes,
    },
    StreamConfig {
        codec: VideoCodec,
        width: u32,
        height: u32,
        fps: u16,
    },
    VideoFrame(VideoFrame),
    Input(InputEvent),
    KeyframeRequest,
    /// Viewer feedback used by the host's rate controller in addition to
    /// transport statistics.
    ReceiverReport {
        highest_seq: u64,
        frames_dropped: u32,
        decode_queue: u16,
    },
    Ping {
        nonce: u64,
        sent_us: u64,
    },
    Pong {
        nonce: u64,
        sent_us: u64,
    },
    /// Host toggles whether the viewer may inject input.
    ControlPermission {
        allowed: bool,
    },
    Bye {
        reason: String,
    },
    /// Audio rides its own QUIC stream. Appended last so no existing variant
    /// tag moves: postcard encodes variants by position.
    AudioFrame(AudioFrame),
    /// Text clipboard, in either direction. Control data: it travels on the
    /// reliable, ordered control stream and is capped by the sender.
    Clipboard {
        text: String,
    },
    /// Either side abandoning transfer `id`. Control data on purpose: the
    /// sender is blocked inside a stream write, so a cancel that shared that
    /// stream could never overtake the bytes it is meant to stop.
    FileCancel {
        id: u64,
    },
}

impl WireMessage {
    /// Logical channel used for AEAD associated data and scheduling.
    pub fn channel(&self) -> Channel {
        match self {
            WireMessage::VideoFrame(_) => Channel::Video,
            WireMessage::AudioFrame(_) => Channel::Audio,
            _ => Channel::Control,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Channel {
    Control = 1,
    Video = 2,
    Audio = 3,
    /// File data on a transport that has no streams of its own (the relay).
    /// Records on this channel carry their own framing, not a [`WireMessage`].
    File = 4,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tag(msg: &WireMessage) -> u8 {
        crate::encode_binary(msg).unwrap()[0]
    }

    /// Postcard encodes enum variants by position, so a variant may only ever be
    /// appended. Pinning the tags stops a well-meaning insert from silently
    /// renumbering every message after it.
    #[test]
    fn variant_tags_are_append_only() {
        assert_eq!(tag(&WireMessage::Confirm { tag: Bytes(vec![0]) }), 0);
        assert_eq!(tag(&WireMessage::StreamConfig { codec: VideoCodec::H264, width: 1, height: 1, fps: 1 }), 1);
        assert_eq!(
            tag(&WireMessage::VideoFrame(VideoFrame {
                seq: 0,
                pts_us: 0,
                sent_us: 0,
                keyframe: false,
                data: Bytes(vec![])
            })),
            2
        );
        assert_eq!(tag(&WireMessage::Input(InputEvent::MouseMove { x: 0.0, y: 0.0 })), 3);
        assert_eq!(tag(&WireMessage::KeyframeRequest), 4);
        assert_eq!(tag(&WireMessage::Bye { reason: String::new() }), 9);
        // New messages go after every existing one.
        assert_eq!(tag(&WireMessage::AudioFrame(AudioFrame { seq: 0, pts_us: 0, data: Bytes(vec![]) })), 10);
        assert_eq!(tag(&WireMessage::Clipboard { text: String::new() }), 11);
        assert_eq!(tag(&WireMessage::FileCancel { id: 1 }), 12);
    }
}
