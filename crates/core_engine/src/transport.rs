//! Transport-agnostic link used by sessions.
//!
//! A [`RawLink`] moves *sealed* records over QUIC ([`crate::network`]) or the
//! TCP/WebSocket fallback ([`crate::relay`]). [`SecureLink`] adds the record
//! layer on top, so both paths carry identical AES-256-GCM ciphertext.

use std::sync::Arc;
use std::time::Duration;

use quinn::{RecvStream, SendStream};
use remoti_proto::bytes::Bytes;
use remoti_proto::wire::{AudioFrame, Channel, VideoFrame, WireMessage};
use remoti_proto::{decode_binary, encode_binary};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use tracing::warn;

use crate::crypto::CryptoError;
use crate::handshake::{HandshakeError, Role, SessionSecrets};

/// Bounded queue sizes; video is intentionally tiny so stale frames are
/// dropped at the source instead of building latency.
pub const CONTROL_QUEUE: usize = 256;
pub const VIDEO_QUEUE: usize = 3;
/// 8 frames is 160 ms of audio: enough to ride out a video-sized burst, small
/// enough that a stalled link never grows latency without bound.
pub const AUDIO_QUEUE: usize = 8;
pub const INBOUND_QUEUE: usize = 64;
/// File transfers are few and long-lived: a small queue of stream pairs is
/// plenty and keeps a peer from parking streams on us without limit.
pub const FILE_QUEUE: usize = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LinkKind {
    /// Direct QUIC over UDP (hole-punched).
    Quic,
    /// TCP/WebSocket through the blind relay (UDP blocked).
    Relay,
}

/// Transport-level statistics sampled by the link pump.
#[derive(Debug, Clone, Copy, Default)]
pub struct TransportStats {
    pub rtt: Duration,
    /// Fraction of packets lost over the last sampling interval (0..1).
    pub loss: f32,
    /// Bytes the transport currently allows in flight (QUIC cwnd), if known.
    pub cwnd: Option<u64>,
    /// Video records accepted but not yet fully written.
    pub video_backlog: usize,
}

#[derive(Debug, thiserror::Error)]
pub enum LinkError {
    #[error("link closed")]
    Closed,
    #[error(transparent)]
    Crypto(#[from] CryptoError),
    #[error(transparent)]
    Codec(#[from] remoti_proto::CodecError),
    #[error(transparent)]
    Handshake(#[from] HandshakeError),
    #[error("peer did not confirm keys in time")]
    ConfirmTimeout,
    #[error("unexpected message before key confirmation")]
    Unconfirmed,
}

/// Record queues connecting a session to a transport pump.
pub struct RawLink {
    pub kind: LinkKind,
    pub control_tx: mpsc::Sender<Vec<u8>>,
    pub video_tx: mpsc::Sender<Vec<u8>>,
    pub audio_tx: mpsc::Sender<Vec<u8>>,
    pub inbound_rx: mpsc::Receiver<(Channel, Vec<u8>)>,
    pub stats_rx: watch::Receiver<TransportStats>,
    /// File transfers ride their own QUIC streams; the relay has none.
    pub files: FileStreams,
    /// Cancelling tears the transport down (after flushing control records).
    pub cancel: CancellationToken,
    /// Cancelled by the pump once it has fully shut down.
    pub done: CancellationToken,
}

/// The pump-side ends of a [`RawLink`].
pub struct RawLinkPump {
    pub control_rx: mpsc::Receiver<Vec<u8>>,
    pub video_rx: mpsc::Receiver<Vec<u8>>,
    pub audio_rx: mpsc::Receiver<Vec<u8>>,
    pub file_open_rx: mpsc::Receiver<FileOpenRequest>,
    pub file_in_tx: mpsc::Sender<FileStream>,
    pub inbound_tx: mpsc::Sender<(Channel, Vec<u8>)>,
    pub stats_tx: watch::Sender<TransportStats>,
    pub cancel: CancellationToken,
    pub done: CancellationToken,
}

/// A bidirectional stream pair carrying one file transfer.
pub type FileStream = (SendStream, RecvStream);

/// Reply channel for "open a file stream": `None` means this transport cannot
/// carry one at all (the relay), which the caller reports as a visible failure.
pub type FileOpenRequest = oneshot::Sender<Option<FileStream>>;

/// The app-facing ends of the file transfer channels.
pub struct FileStreams {
    pub open_tx: mpsc::Sender<FileOpenRequest>,
    accept: Option<mpsc::Receiver<FileStream>>,
}

impl FileStreams {
    fn new(open_tx: mpsc::Sender<FileOpenRequest>, accept_rx: mpsc::Receiver<FileStream>) -> Self {
        Self { open_tx, accept: Some(accept_rx) }
    }
}

impl FileStreams {
    /// Whether this transport can carry files at all.
    pub fn is_live(&self) -> bool {
        !self.open_tx.is_closed()
    }

    /// Hands the accepted-stream end to the session that owns it; the sender
    /// keeps `open_tx` so it can still ask for a stream only it may open.
    pub fn take_accept(&mut self) -> Option<mpsc::Receiver<FileStream>> {
        self.accept.take()
    }
}

/// How long a closing pump may spend flushing queued control records.
pub const FLUSH_TIMEOUT: Duration = Duration::from_millis(300);

pub fn raw_link(kind: LinkKind, cancel: CancellationToken) -> (RawLink, RawLinkPump) {
    let (control_tx, control_rx) = mpsc::channel(CONTROL_QUEUE);
    let (video_tx, video_rx) = mpsc::channel(VIDEO_QUEUE);
    let (audio_tx, audio_rx) = mpsc::channel(AUDIO_QUEUE);
    let (inbound_tx, inbound_rx) = mpsc::channel(INBOUND_QUEUE);
    let (stats_tx, stats_rx) = watch::channel(TransportStats::default());
    let (file_open_tx, file_open_rx) = mpsc::channel(FILE_QUEUE);
    let (file_in_tx, file_in_rx) = mpsc::channel(FILE_QUEUE);
    let done = CancellationToken::new();
    (
        RawLink {
            kind,
            control_tx,
            video_tx,
            audio_tx,
            inbound_rx,
            stats_rx,
            files: FileStreams::new(file_open_tx, file_in_rx),
            cancel: cancel.clone(),
            done: done.clone(),
        },
        RawLinkPump { control_rx, video_rx, audio_rx, file_open_rx, file_in_tx, inbound_tx, stats_tx, cancel, done },
    )
}

/// Outcome of offering a video frame to the link.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoSend {
    Queued,
    /// Queue full: the frame was dropped to protect latency.
    Dropped,
}

/// Cloneable sending half of a [`SecureLink`].
#[derive(Clone)]
pub struct SecureSender {
    secrets: Arc<SessionSecrets>,
    control_tx: mpsc::Sender<Vec<u8>>,
    video_tx: mpsc::Sender<Vec<u8>>,
    audio_tx: mpsc::Sender<Vec<u8>>,
}

impl SecureSender {
    pub async fn send(&self, msg: &WireMessage) -> Result<(), LinkError> {
        let plain = encode_binary(msg)?;
        let rec = self.secrets.sealer.seal(msg.channel(), &plain)?;
        match msg.channel() {
            Channel::Control => self.control_tx.send(rec).await.map_err(|_| LinkError::Closed),
            Channel::Video => self.video_tx.send(rec).await.map_err(|_| LinkError::Closed),
            Channel::Audio => self.audio_tx.send(rec).await.map_err(|_| LinkError::Closed),
        }
    }

    /// Non-blocking video send; never waits behind congestion.
    pub fn try_send_video(&self, frame: VideoFrame) -> Result<VideoSend, LinkError> {
        let permit = match self.video_tx.try_reserve() {
            Ok(p) => p,
            Err(mpsc::error::TrySendError::Full(())) => return Ok(VideoSend::Dropped),
            Err(mpsc::error::TrySendError::Closed(())) => return Err(LinkError::Closed),
        };
        let plain = encode_binary(&WireMessage::VideoFrame(frame))?;
        permit.send(self.secrets.sealer.seal(Channel::Video, &plain)?);
        Ok(VideoSend::Queued)
    }

    /// Non-blocking audio send. Audio is realtime: when the queue is full the
    /// frame is dropped rather than allowed to build delay.
    pub fn try_send_audio(&self, frame: AudioFrame) -> Result<VideoSend, LinkError> {
        let permit = match self.audio_tx.try_reserve() {
            Ok(p) => p,
            Err(mpsc::error::TrySendError::Full(())) => return Ok(VideoSend::Dropped),
            Err(mpsc::error::TrySendError::Closed(())) => return Err(LinkError::Closed),
        };
        let plain = encode_binary(&WireMessage::AudioFrame(frame))?;
        permit.send(self.secrets.sealer.seal(Channel::Audio, &plain)?);
        Ok(VideoSend::Queued)
    }
}

pub struct SecureLink {
    pub kind: LinkKind,
    pub sender: SecureSender,
    pub stats: watch::Receiver<TransportStats>,
    /// File streams, when the transport has any (QUIC does, the relay does not).
    /// Taken once by the session via [`SecureLink::take_files`].
    pub files: Option<FileStreams>,
    pub cancel: CancellationToken,
    done: CancellationToken,
    secrets: Arc<SessionSecrets>,
    inbound: mpsc::Receiver<(Channel, Vec<u8>)>,
}

impl SecureLink {
    /// Wraps a raw link and runs key confirmation in both directions.
    pub async fn establish(raw: RawLink, secrets: Arc<SessionSecrets>, wait: Duration) -> Result<Self, LinkError> {
        let mut link = SecureLink {
            kind: raw.kind,
            sender: SecureSender {
                secrets: secrets.clone(),
                control_tx: raw.control_tx,
                video_tx: raw.video_tx,
                audio_tx: raw.audio_tx,
            },
            stats: raw.stats_rx,
            files: Some(raw.files),
            cancel: raw.cancel,
            done: raw.done,
            secrets,
            inbound: raw.inbound_rx,
        };
        // Ordering matters for password safety: the viewer proves knowledge
        // first, and the host only answers after verifying it. A fake viewer
        // therefore never receives host-keyed data it could use to test
        // password guesses offline; every guess costs it one online attempt,
        // which the host counts towards its lockout.
        let tag = Bytes(link.secrets.local_confirmation());
        let role = link.secrets.role;
        let confirmed = timeout(wait, async {
            if role == Role::Viewer {
                link.sender.send(&WireMessage::Confirm { tag: tag.clone() }).await?;
            }
            loop {
                match link.recv_raw().await? {
                    WireMessage::Confirm { tag: remote } => {
                        link.secrets.verify_remote(remote.as_slice())?;
                        break;
                    }
                    // Host video may overtake its Confirm on independent QUIC
                    // streams; it authenticated, but is dropped until confirmed.
                    WireMessage::VideoFrame(_) | WireMessage::AudioFrame(_) if role == Role::Viewer => continue,
                    _ => return Err(LinkError::Unconfirmed),
                }
            }
            if role == Role::Host {
                link.sender.send(&WireMessage::Confirm { tag }).await?;
            }
            Ok::<(), LinkError>(())
        })
        .await
        // Different keys (wrong password, tampered transcript) surface as AEAD
        // failures on the peer's Confirm record.
        .map(|r| match r {
            Err(LinkError::Crypto(CryptoError::BadRecord)) => Err(LinkError::Handshake(HandshakeError::Confirmation)),
            other => other,
        });
        match confirmed {
            Ok(Ok(())) => Ok(link),
            Ok(Err(e)) => {
                link.cancel.cancel();
                Err(e)
            }
            Err(_) => {
                link.cancel.cancel();
                Err(LinkError::ConfirmTimeout)
            }
        }
    }

    async fn recv_raw(&mut self) -> Result<WireMessage, LinkError> {
        loop {
            let (channel, rec) = self.inbound.recv().await.ok_or(LinkError::Closed)?;
            match self.secrets.opener.open(channel, rec) {
                Ok(plain) => {
                    let msg: WireMessage = decode_binary(&plain)?;
                    if msg.channel() != channel {
                        warn!("message arrived on the wrong channel; dropping");
                        continue;
                    }
                    return Ok(msg);
                }
                // Replays/stale records are expected noise on lossy paths.
                Err(CryptoError::Replay(seq)) => {
                    warn!(seq, "dropping replayed or stale record");
                }
                Err(e) => return Err(e.into()),
            }
        }
    }

    /// Next authenticated message; `Err(Closed)` when the transport ends.
    pub async fn recv(&mut self) -> Result<WireMessage, LinkError> {
        self.recv_raw().await
    }

    /// Hands the file stream channels to the session's transfer manager. Only
    /// one manager may own them, so this yields the streams exactly once.
    pub fn take_files(&mut self) -> Option<FileStreams> {
        self.files.take()
    }

    pub fn close(&self) {
        self.cancel.cancel();
    }

    /// Closes the link after queued control records (e.g. `Bye`) are flushed.
    pub async fn shutdown(&self) {
        self.cancel.cancel();
        let _ = timeout(FLUSH_TIMEOUT * 2, self.done.cancelled()).await;
    }
}

impl Drop for SecureLink {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}
