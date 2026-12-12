//! Length-prefixed framing for the agent's stdio channel, plus the supervisor
//! that keeps one `remoti-agent` alive behind the window.
//!
//! Frame: `len: u32 LE (kind + payload) || kind: u8 || payload`, exactly as
//! `crates/core_engine/src/ipc.rs` writes it.

use serde_json::Value;

pub const KIND_JSON: u8 = 0x01;
pub const KIND_VIDEO: u8 = 0x02;
pub const MAX_FRAME: usize = 16 * 1024 * 1024;
/// `pts_us: u64 || seq: u32 || flags: u8 || codec: u8 || reserved: u16`.
pub const VIDEO_HEADER: usize = 16;

#[derive(Debug)]
pub enum Frame {
    /// A UI event, parsed.
    Json(Value),
    /// A video access unit body: the 16-byte header plus the Annex B payload.
    Video(Vec<u8>),
}

#[derive(Debug, thiserror::Error)]
pub enum FramingError {
    #[error("invalid frame length {0}")]
    Length(u32),
    #[error("unknown frame kind {0}")]
    Kind(u8),
    #[error("short video frame ({0} bytes)")]
    ShortVideo(usize),
    #[error("malformed event JSON: {0}")]
    Json(#[from] serde_json::Error),
}

/// Incremental decoder: chunks accumulate until a whole frame is available.
#[derive(Default)]
pub struct FrameReader {
    buf: Vec<u8>,
    start: usize,
}

impl FrameReader {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<Frame>, FramingError> {
        self.buf.extend_from_slice(chunk);
        let mut out = Vec::new();
        loop {
            let pending = &self.buf[self.start..];
            if pending.len() < 4 {
                break;
            }
            let len = u32::from_le_bytes([pending[0], pending[1], pending[2], pending[3]]);
            if len == 0 || len as usize > MAX_FRAME {
                return Err(FramingError::Length(len));
            }
            if pending.len() < 4 + len as usize {
                break;
            }
            let body = &pending[4..4 + len as usize];
            let kind = body[0];
            let payload = &body[1..];
            match kind {
                KIND_JSON => out.push(Frame::Json(serde_json::from_slice(payload)?)),
                KIND_VIDEO => {
                    if payload.len() < VIDEO_HEADER {
                        return Err(FramingError::ShortVideo(payload.len()));
                    }
                    out.push(Frame::Video(payload.to_vec()));
                }
                other => return Err(FramingError::Kind(other)),
            }
            self.start += 4 + len as usize;
        }
        if self.start == self.buf.len() {
            self.buf.clear();
            self.start = 0;
        } else if self.start > 1 << 20 {
            self.buf.drain(..self.start);
            self.start = 0;
        }
        Ok(out)
    }
}

/// Wraps a JSON command in the stdio frame layout.
pub fn encode_json(value: &Value) -> Vec<u8> {
    let body = serde_json::to_vec(value).expect("JSON value serializes");
    let mut out = Vec::with_capacity(5 + body.len());
    out.extend_from_slice(&((body.len() + 1) as u32).to_le_bytes());
    out.push(KIND_JSON);
    out.extend_from_slice(&body);
    out
}

/// Splits a video frame body into its header fields and Annex B payload.
#[cfg(test)]
pub fn split_video(body: &[u8]) -> (u64, u32, bool, u8, &[u8]) {
    let pts_us = u64::from_le_bytes(body[0..8].try_into().expect("8 bytes"));
    let seq = u32::from_le_bytes(body[8..12].try_into().expect("4 bytes"));
    let keyframe = body[12] & 1 == 1;
    let codec = body[13];
    (pts_us, seq, keyframe, codec, &body[VIDEO_HEADER..])
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn video_body(seq: u32, keyframe: bool, data: &[u8]) -> Vec<u8> {
        let mut body = Vec::new();
        body.extend_from_slice(&1234u64.to_le_bytes());
        body.extend_from_slice(&seq.to_le_bytes());
        body.push(u8::from(keyframe));
        body.push(1);
        body.extend_from_slice(&[0, 0]);
        body.extend_from_slice(data);
        body
    }

    fn wrap(kind: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = ((payload.len() + 1) as u32).to_le_bytes().to_vec();
        out.push(kind);
        out.extend_from_slice(payload);
        out
    }

    #[test]
    fn decodes_json_and_video_frames() {
        let event = json!({"type": "ready", "version": "0.1.0", "platform": "macos"});
        let mut stream = wrap(KIND_JSON, serde_json::to_vec(&event).unwrap().as_slice());
        stream.extend(wrap(KIND_VIDEO, &video_body(7, true, &[9, 9, 9])));
        let frames = FrameReader::new().push(&stream).unwrap();
        assert_eq!(frames.len(), 2);
        match &frames[0] {
            Frame::Json(v) => assert_eq!(v["type"], "ready"),
            other => panic!("expected json, got {other:?}"),
        }
        match &frames[1] {
            Frame::Video(body) => {
                let (pts, seq, keyframe, codec, data) = split_video(body);
                assert_eq!((pts, seq, keyframe, codec), (1234, 7, true, 1));
                assert_eq!(data, &[9, 9, 9]);
            }
            other => panic!("expected video, got {other:?}"),
        }
    }

    #[test]
    fn reassembles_frames_split_across_chunks() {
        let event = json!({"type": "host.stopped"});
        let stream = wrap(KIND_JSON, serde_json::to_vec(&event).unwrap().as_slice());
        let mut reader = FrameReader::new();
        assert!(reader.push(&stream[..3]).unwrap().is_empty());
        assert!(reader.push(&stream[3..7]).unwrap().is_empty());
        let frames = reader.push(&stream[7..]).unwrap();
        assert_eq!(frames.len(), 1);
    }

    #[test]
    fn rejects_bad_lengths_and_kinds() {
        let mut reader = FrameReader::new();
        assert!(matches!(reader.push(&[0, 0, 0, 0]), Err(FramingError::Length(0))));
        let mut reader = FrameReader::new();
        let huge = ((MAX_FRAME as u32) + 1).to_le_bytes();
        assert!(matches!(reader.push(&huge), Err(FramingError::Length(_))));
        let mut reader = FrameReader::new();
        assert!(matches!(reader.push(&wrap(0x7f, b"x")), Err(FramingError::Kind(0x7f))));
        let mut reader = FrameReader::new();
        assert!(matches!(reader.push(&wrap(KIND_VIDEO, b"short")), Err(FramingError::ShortVideo(5))));
    }

    #[test]
    fn encodes_commands_the_agent_accepts() {
        let bytes = encode_json(&json!({"type": "host.start", "allowControl": true}));
        let len = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
        assert_eq!(len as usize, bytes.len() - 4);
        assert_eq!(bytes[4], KIND_JSON);
        let value: Value = serde_json::from_slice(&bytes[5..]).unwrap();
        assert_eq!(value, json!({"type": "host.start", "allowControl": true}));
    }
}
