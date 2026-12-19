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
use tracing::{debug, warn};

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};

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
    /// Sealed file records for a transport that has no streams (the relay).
    pub file_rec_tx: mpsc::Sender<Vec<u8>>,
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
    pub file_rec_rx: mpsc::Receiver<Vec<u8>>,
    pub file_open_rx: mpsc::Receiver<FileOpenRequest>,
    pub file_in_tx: mpsc::Sender<FileStream>,
    pub inbound_tx: mpsc::Sender<(Channel, Vec<u8>)>,
    pub stats_tx: watch::Sender<TransportStats>,
    pub cancel: CancellationToken,
    pub done: CancellationToken,
}

/// Microseconds since the Unix epoch: the one clock two machines can compare,
/// which is what a receiver needs to measure one-way delay.
pub fn epoch_micros() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_micros().min(u128::from(u64::MAX)) as u64)
        .unwrap_or(0)
}

/// One half of a file transfer, abstracted over the transport that carries it.
///
/// QUIC gives a file its own stream, so the halves are the stream's ends. The
/// relay has no streams, so the halves are records on a channel with their own
/// credit window. The transfer logic never learns which it has.
pub type BoxFut<'a, T> = std::pin::Pin<Box<dyn std::future::Future<Output = T> + Send + 'a>>;

/// Why a stream operation failed. Every cause is the same to a transfer: the
/// bytes it expected are not coming.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum FileIoError {
    #[error("the peer stopped sending")]
    Closed,
}

pub trait FileSink: Send {
    fn write_all<'a>(&'a mut self, buf: &'a [u8]) -> BoxFut<'a, Result<(), FileIoError>>;
    /// Clean end: the receiver reads this as a complete file.
    fn finish<'a>(&'a mut self) -> BoxFut<'a, ()>;
    /// Abrupt end: the receiver must see a truncation, never a complete file.
    fn abort<'a>(&'a mut self) -> BoxFut<'a, ()>;
}

pub trait FileSource: Send {
    fn read_exact<'a>(&'a mut self, buf: &'a mut [u8]) -> BoxFut<'a, Result<(), FileIoError>>;
    fn stop<'a>(&'a mut self) -> BoxFut<'a, ()>;
}

/// A bidirectional stream pair carrying one file transfer.
pub type FileStream = (Box<dyn FileSink>, Box<dyn FileSource>);

impl FileSink for Box<dyn FileSink> {
    fn write_all<'a>(&'a mut self, buf: &'a [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        (**self).write_all(buf)
    }
    fn finish<'a>(&'a mut self) -> BoxFut<'a, ()> {
        (**self).finish()
    }
    fn abort<'a>(&'a mut self) -> BoxFut<'a, ()> {
        (**self).abort()
    }
}

impl FileSource for Box<dyn FileSource> {
    fn read_exact<'a>(&'a mut self, buf: &'a mut [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        (**self).read_exact(buf)
    }
    fn stop<'a>(&'a mut self) -> BoxFut<'a, ()> {
        (**self).stop()
    }
}

/// Records per tunneled file transfer. Small on purpose: the tunnel is one
/// ordered stream, so a chunk is the longest a video frame can wait behind a
/// file, and 8 KiB is a fraction of a frame interval on any link worth using.
pub const RELAY_FILE_CHUNK: usize = 8 * 1024;
/// How much file data may sit unacknowledged in the tunnel. This is what keeps
/// a receiver with a slow disk from being overrun: a record cannot be skipped,
/// and a gap would corrupt the file, so the sender has to be paced instead.
const RELAY_FILE_WINDOW: u64 = 256 * 1024;
/// Records waiting for the tunnel before the sender is made to wait.
const RELAY_FILE_QUEUE: usize = 16;
/// The receiver acknowledges every this many bytes it has taken off the tunnel.
const RELAY_ACK_STEP: u64 = 64 * 1024;
/// Deep enough that the credit window, not the queue, is what paces a sender.
const RELAY_CHUNK_QUEUE: usize = 64;

pub(crate) const FILE_DATA: u8 = 0;
const FILE_FIN: u8 = 1;
const FILE_ABORT: u8 = 2;
const FILE_VERDICT: u8 = 3;
const FILE_ACK: u8 = 4;

fn file_frame(kind: u8, id: u64, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(9 + payload.len());
    out.push(kind);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

fn parse_file_frame(plain: &[u8]) -> Option<(u8, u64, &[u8])> {
    if plain.len() < 9 {
        return None;
    }
    let id = u64::from_be_bytes(plain[1..9].try_into().ok()?);
    Some((plain[0], id, &plain[9..]))
}

/// The sending side of one transfer, as the credit window sees it.
struct Outgoing {
    acked: Arc<AtomicU64>,
    credit: Arc<tokio::sync::Notify>,
    verdict: mpsc::Sender<Vec<u8>>,
}

#[derive(Default)]
struct RelayFileState {
    outgoing: HashMap<u64, Outgoing>,
    incoming: HashMap<u64, mpsc::Sender<Vec<u8>>>,
}

/// File transfers over a transport that has no streams of its own.
///
/// Records carry their own framing — `kind || id || payload` — sealed under
/// [`Channel::File`], so the relay only ever forwards ciphertext. The receiver
/// acknowledges what it has taken off the tunnel and the sender keeps at most
/// [`RELAY_FILE_WINDOW`] unacknowledged, which is the only flow control an
/// ordered tunnel can offer.
pub struct RelayFileIo {
    records: mpsc::Sender<Vec<u8>>,
    secrets: Arc<SessionSecrets>,
    state: std::sync::Mutex<RelayFileState>,
    accept: mpsc::Sender<FileStream>,
    next_id: AtomicU64,
}

impl RelayFileIo {
    fn new(records: mpsc::Sender<Vec<u8>>, secrets: Arc<SessionSecrets>) -> (Arc<Self>, mpsc::Receiver<FileStream>) {
        let (accept, accepted) = mpsc::channel(FILE_QUEUE);
        let io = Arc::new(Self {
            records,
            secrets,
            state: std::sync::Mutex::new(RelayFileState::default()),
            accept,
            next_id: AtomicU64::new(1),
        });
        (io, accepted)
    }

    /// Starts an outgoing transfer under a fresh id.
    fn open(&self) -> Option<FileStream> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let acked = Arc::new(AtomicU64::new(0));
        let credit = Arc::new(tokio::sync::Notify::new());
        let (verdict_tx, verdict_rx) = mpsc::channel(4);
        let Ok(mut state) = self.state.lock() else { return None };
        state.outgoing.insert(id, Outgoing { acked: acked.clone(), credit: credit.clone(), verdict: verdict_tx });
        drop(state);
        let sink = Box::new(RelaySink {
            id,
            records: self.records.clone(),
            secrets: self.secrets.clone(),
            acked: Some(acked),
            credit: Some(credit),
            sent: 0,
            kind: FILE_DATA,
        });
        let source = Box::new(RelaySource {
            id,
            chunks: None,
            verdict: Some(verdict_rx),
            records: self.records.clone(),
            secrets: self.secrets.clone(),
            buf: Vec::new(),
            pos: 0,
            received: 0,
            acked: 0,
        });
        Some((sink, source))
    }

    /// Routes one decrypted file record. Data waits for the receiver's queue
    /// rather than being dropped: a missing record is a corrupt file.
    async fn deliver(&self, plain: &[u8]) {
        let Some((kind, id, payload)) = parse_file_frame(plain) else {
            warn!("short file record; dropping");
            return;
        };
        match kind {
            FILE_ACK => {
                if payload.len() < 8 {
                    return;
                }
                let acked = u64::from_be_bytes(payload[..8].try_into().unwrap_or([0; 8]));
                let target = self
                    .state
                    .lock()
                    .ok()
                    .and_then(|s| s.outgoing.get(&id).map(|o| (o.acked.clone(), o.credit.clone())));
                if let Some((cell, credit)) = target {
                    cell.fetch_max(acked, Ordering::Relaxed);
                    credit.notify_waiters();
                }
            }
            FILE_VERDICT => {
                let target = self.state.lock().ok().and_then(|s| s.outgoing.get(&id).map(|o| o.verdict.clone()));
                if let Some(tx) = target {
                    let _ = tx.try_send(payload.to_vec());
                }
            }
            FILE_DATA | FILE_FIN | FILE_ABORT => {
                let queue = {
                    let mut state = match self.state.lock() {
                        Ok(s) => s,
                        Err(_) => return,
                    };
                    match state.incoming.get(&id) {
                        Some(tx) => Some(tx.clone()),
                        None => {
                            let (tx, rx) = mpsc::channel(RELAY_CHUNK_QUEUE);
                            // The peer is receiving from us: hand the session a
                            // verdict writer and a source that acks as it goes.
                            let pair: FileStream = (
                                Box::new(RelaySink {
                                    id,
                                    records: self.records.clone(),
                                    secrets: self.secrets.clone(),
                                    acked: None,
                                    credit: None,
                                    sent: 0,
                                    kind: FILE_VERDICT,
                                }),
                                Box::new(RelaySource {
                                    id,
                                    chunks: Some(rx),
                                    verdict: None,
                                    records: self.records.clone(),
                                    secrets: self.secrets.clone(),
                                    buf: Vec::new(),
                                    pos: 0,
                                    received: 0,
                                    acked: 0,
                                }),
                            );
                            if self.accept.try_send(pair).is_err() {
                                warn!(id, "no room for an incoming file; refusing it");
                                return;
                            }
                            state.incoming.insert(id, tx.clone());
                            Some(tx)
                        }
                    }
                };
                match kind {
                    FILE_DATA => {
                        if let Some(tx) = queue
                            && tx.send(payload.to_vec()).await.is_err()
                        {
                            debug!(id, "incoming file went away");
                        }
                    }
                    _ => {
                        // End of stream (or an abort): closing the queue is what
                        // the reader sees, and a missing terminator is a
                        // truncation it will report.
                        if let Ok(mut state) = self.state.lock() {
                            state.incoming.remove(&id);
                        }
                    }
                }
            }
            other => debug!(kind = other, "unknown file record kind"),
        }
    }
}

/// Writes file bytes as framed tunnel records.
struct RelaySink {
    id: u64,
    records: mpsc::Sender<Vec<u8>>,
    secrets: Arc<SessionSecrets>,
    /// Present on the sending side only: the credit window applies to data,
    /// never to a verdict.
    acked: Option<Arc<AtomicU64>>,
    credit: Option<Arc<tokio::sync::Notify>>,
    sent: u64,
    /// What this half's bytes mean: file data for the sender, the receiver's
    /// verdict for the other side. Same framing, different kind, because the
    /// peer has to route them to different places.
    kind: u8,
}

impl RelaySink {
    fn frame_kind(&self) -> u8 {
        self.kind
    }

    async fn put(&self, kind: u8, payload: &[u8]) -> Result<(), FileIoError> {
        let plain = file_frame(kind, self.id, payload);
        let rec = self.secrets.sealer.seal(Channel::File, &plain).map_err(|_| FileIoError::Closed)?;
        self.records.send(rec).await.map_err(|_| FileIoError::Closed)
    }

    /// Waits until the window has room for `want` more bytes.
    async fn wait_for_credit(&self, want: u64) {
        let (Some(acked), Some(credit)) = (&self.acked, &self.credit) else { return };
        loop {
            let in_flight = self.sent.saturating_sub(acked.load(Ordering::Relaxed));
            if in_flight + want <= RELAY_FILE_WINDOW {
                return;
            }
            // Register before re-checking, so an ack that lands in between is
            // not lost.
            let notified = credit.notified();
            let in_flight = self.sent.saturating_sub(acked.load(Ordering::Relaxed));
            if in_flight + want <= RELAY_FILE_WINDOW {
                return;
            }
            notified.await;
        }
    }
}

impl FileSink for RelaySink {
    fn write_all<'a>(&'a mut self, buf: &'a [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        Box::pin(async move {
            let kind = self.frame_kind();
            for chunk in buf.chunks(RELAY_FILE_CHUNK) {
                self.wait_for_credit(chunk.len() as u64).await;
                self.put(kind, chunk).await?;
                self.sent += chunk.len() as u64;
            }
            Ok(())
        })
    }

    fn finish<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            // A verdict is complete once written; only a data stream needs a
            // terminator, and sending one on the verdict channel would look
            // like the end of the peer's file.
            if self.kind == FILE_DATA {
                let _ = self.put(FILE_FIN, &[]).await;
            }
        })
    }

    fn abort<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            if self.kind == FILE_DATA {
                let _ = self.put(FILE_ABORT, &[]).await;
            }
        })
    }
}

/// Reads file bytes out of framed tunnel records, acknowledging what it takes.
struct RelaySource {
    id: u64,
    /// Incoming file data, when this side is the receiver.
    chunks: Option<mpsc::Receiver<Vec<u8>>>,
    /// The peer's verdict, when this side is the sender.
    verdict: Option<mpsc::Receiver<Vec<u8>>>,
    records: mpsc::Sender<Vec<u8>>,
    secrets: Arc<SessionSecrets>,
    buf: Vec<u8>,
    pos: usize,
    received: u64,
    acked: u64,
}

impl RelaySource {
    async fn next_chunk(&mut self) -> Result<Vec<u8>, FileIoError> {
        if let Some(verdict) = &mut self.verdict {
            return verdict.recv().await.ok_or(FileIoError::Closed);
        }
        let Some(chunks) = &mut self.chunks else { return Err(FileIoError::Closed) };
        let chunk = chunks.recv().await.ok_or(FileIoError::Closed)?;
        self.received += chunk.len() as u64;
        if self.received - self.acked >= RELAY_ACK_STEP {
            self.acked = self.received;
            let plain = file_frame(FILE_ACK, self.id, &self.received.to_be_bytes());
            if let Ok(rec) = self.secrets.sealer.seal(Channel::File, &plain) {
                // A dropped ack is harmless: the next one carries the total.
                let _ = self.records.try_send(rec);
            }
        }
        Ok(chunk)
    }

    async fn read_exact_inner(&mut self, out: &mut [u8]) -> Result<(), FileIoError> {
        let mut done = 0;
        while done < out.len() {
            if self.pos >= self.buf.len() {
                self.buf = self.next_chunk().await?;
                self.pos = 0;
                if self.buf.is_empty() {
                    continue;
                }
            }
            let take = (self.buf.len() - self.pos).min(out.len() - done);
            out[done..done + take].copy_from_slice(&self.buf[self.pos..self.pos + take]);
            self.pos += take;
            done += take;
        }
        Ok(())
    }
}

impl FileSource for RelaySource {
    fn read_exact<'a>(&'a mut self, buf: &'a mut [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        Box::pin(async move { self.read_exact_inner(buf).await })
    }

    fn stop<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            self.chunks = None;
        })
    }
}

/// A QUIC stream end as a [`FileSink`].
struct QuicSink(SendStream);

impl FileSink for QuicSink {
    fn write_all<'a>(&'a mut self, buf: &'a [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        Box::pin(async move { self.0.write_all(buf).await.map_err(|_| FileIoError::Closed) })
    }
    fn finish<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            let _ = self.0.finish();
        })
    }
    fn abort<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            let _ = self.0.reset(quinn::VarInt::from_u32(0));
        })
    }
}

/// A QUIC stream end as a [`FileSource`].
struct QuicSource(RecvStream);

impl FileSource for QuicSource {
    fn read_exact<'a>(&'a mut self, buf: &'a mut [u8]) -> BoxFut<'a, Result<(), FileIoError>> {
        Box::pin(async move { self.0.read_exact(buf).await.map_err(|_| FileIoError::Closed) })
    }
    fn stop<'a>(&'a mut self) -> BoxFut<'a, ()> {
        Box::pin(async move {
            let _ = self.0.stop(quinn::VarInt::from_u32(0));
        })
    }
}

/// Wraps a QUIC stream pair for the transfer logic.
pub fn quic_file_stream(send: SendStream, recv: RecvStream) -> FileStream {
    (Box::new(QuicSink(send)), Box::new(QuicSource(recv)))
}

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

    /// File transfers over a record tunnel: no stream to accept, a pair the
    /// transport builds from its own framing.
    fn relay(open_tx: mpsc::Sender<FileOpenRequest>, accept_rx: mpsc::Receiver<FileStream>) -> Self {
        Self { open_tx, accept: Some(accept_rx) }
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
    let (file_rec_tx, file_rec_rx) = mpsc::channel(RELAY_FILE_QUEUE);
    let done = CancellationToken::new();
    (
        RawLink {
            kind,
            control_tx,
            video_tx,
            audio_tx,
            file_rec_tx,
            inbound_rx,
            stats_rx,
            files: FileStreams::new(file_open_tx, file_in_rx),
            cancel: cancel.clone(),
            done: done.clone(),
        },
        RawLinkPump {
            control_rx,
            video_rx,
            audio_rx,
            file_rec_rx,
            file_open_rx,
            file_in_tx,
            inbound_tx,
            stats_tx,
            cancel,
            done,
        },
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
            // File data is sealed by the transfer that owns it, not sent as a
            // message; no `WireMessage` ever reports this channel.
            Channel::File => unreachable!("file records do not travel as messages"),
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
    /// File streams, when the transport has any. QUIC hands over its streams;
    /// the relay hands over framed records with their own credit window.
    /// Taken once by the session via [`SecureLink::take_files`].
    pub files: Option<FileStreams>,
    /// The relay's file carrier, when this link has no streams of its own.
    relay_files: Option<Arc<RelayFileIo>>,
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
            relay_files: None,
            cancel: raw.cancel,
            done: raw.done,
            secrets: secrets.clone(),
            inbound: raw.inbound_rx,
        };
        // A transport with no streams of its own still carries files: records
        // on the file channel, paced by the receiver's acknowledgements.
        if link.kind == LinkKind::Relay {
            let (io, accepted) = RelayFileIo::new(raw.file_rec_tx, secrets.clone());
            let (open_tx, mut open_rx) = mpsc::channel::<FileOpenRequest>(FILE_QUEUE);
            let opener = io.clone();
            tokio::spawn(async move {
                while let Some(reply) = open_rx.recv().await {
                    let _ = reply.send(opener.open());
                }
            });
            link.relay_files = Some(io);
            link.files = Some(FileStreams::relay(open_tx, accepted));
        }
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
                    // File records are not messages; they belong to a transfer
                    // and never surface to the session loop.
                    if channel == Channel::File {
                        if let Some(io) = self.relay_files.clone() {
                            io.deliver(&plain).await;
                        } else {
                            debug!("file record on a transport that has streams; dropping");
                        }
                        continue;
                    }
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
