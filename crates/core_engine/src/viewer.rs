//! Viewer side: offer, connect (QUIC first, relay fallback), receive video for
//! the UI, forward local input, and reconnect automatically on path loss.

use std::sync::Arc;
use std::time::{Duration, Instant};

use remoti_proto::bytes::Bytes;
use remoti_proto::encode_binary;
use remoti_proto::input::InputEvent;
use remoti_proto::peer::{Answer, Capabilities, PeerSignal, VideoCodec};
use remoti_proto::signaling::{ClientMessage, DeviceId, SessionId};
use remoti_proto::wire::{AudioFrame, WireMessage};
use ring::rand::{SecureRandom as _, SystemRandom};
use tokio::sync::{mpsc, watch};
use tokio::time::{interval, sleep, timeout};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::audio;
use crate::file_transfer::{FileCommand, FileManager};
use crate::handshake::{HandshakeError, ViewerHandshake};
use crate::ipc::{ClipboardDirection, SessionRole, SessionState, UiEvent, UiSink, VideoPacket, webcodecs_codec};
use crate::network;
use crate::relay;
use crate::router::{Router, SessionInbox};
use crate::signaling::SignalingSender;
use crate::transport::{LinkError, LinkKind, SecureLink};

const ANSWER_WAIT: Duration = Duration::from_secs(15);
const QUIC_WAIT: Duration = Duration::from_secs(6);
const RELAY_WAIT: Duration = Duration::from_secs(12);
const CONFIRM_WAIT: Duration = Duration::from_secs(5);
/// Ceiling on the reconnect backoff. Retrying itself has no attempt limit: a
/// network that is down for a minute is not a reason to end a session the user
/// is still sitting in front of.
const MAX_BACKOFF: Duration = Duration::from_secs(10);
const PEER_SILENCE: Duration = Duration::from_secs(10);
/// How long direct QUIC gets before the relay is offered instead. A good
/// network completes the dial and handshake well inside this; a network where
/// direct cannot work no longer costs the user the full session window.
const DIRECT_PHASE: Duration = Duration::from_secs(3);

const KEYFRAME_REQUEST_GAP: Duration = Duration::from_millis(500);

#[derive(Debug)]
pub enum ViewerCommand {
    Input(InputEvent),
    /// Mute or unmute playback without ending the session.
    RequestKeyframe,
    Report {
        frames_dropped: u32,
        decode_queue: u16,
    },
    Disconnect,
}

pub struct ViewerContext {
    pub viewer_id: DeviceId,
    pub host_id: DeviceId,
    pub password: String,
    pub signaling: SignalingSender,
    pub router: Router,
    pub ui: UiSink,
    pub stun: Vec<String>,
    pub udp_port: u16,
    /// Skip direct QUIC (networks known to block UDP).
    pub force_relay: bool,
    /// Codecs the UI can decode, offered to the host.
    pub codecs: Vec<VideoCodec>,
    /// Start with playback enabled. Off by default.
    pub audio: bool,
    /// Live mute switch from the shell (`viewer.setAudio`).
    pub audio_enabled: watch::Receiver<bool>,
    /// Where files the host offers are stored on this machine.
    pub file_dir: std::path::PathBuf,
    /// Shell-driven file transfers, shared across reconnects so a
    /// `viewer.sendFile` issued mid-reconnect still lands.
    pub file_commands: Arc<tokio::sync::Mutex<mpsc::Receiver<FileCommand>>>,
    pub cancel: CancellationToken,
}

#[derive(Debug, thiserror::Error)]
enum AttemptError {
    #[error("host rejected the connection: {0:?}")]
    Rejected(remoti_proto::peer::RejectReason),
    #[error("wrong password")]
    Auth,
    #[error("host is offline")]
    HostOffline,
    #[error("no answer from host")]
    NoAnswer,
    #[error("handshake: {0}")]
    Handshake(HandshakeError),
    #[error("peer unreachable over udp and tcp")]
    Unreachable,
    #[error("relay: {0}")]
    Relay(#[from] relay::RelayError),
    #[error("link: {0}")]
    Link(LinkError),
    #[error("signaling unavailable")]
    Signaling,
}

impl AttemptError {
    /// Errors that a retry cannot fix (and that would burn the host's lockout).
    fn is_final(&self) -> bool {
        match self {
            // The host may be finishing a previous session; worth a retry.
            AttemptError::Rejected(remoti_proto::peer::RejectReason::Busy) => false,
            // A rate limit is a "come back later", not a verdict: the host's own
            // budget refills, and a viewer that ends the session here would turn
            // the host's protection into a connection bug for its own user.
            AttemptError::Rejected(remoti_proto::peer::RejectReason::RateLimited) => false,
            AttemptError::Rejected(_) | AttemptError::Auth | AttemptError::Handshake(_) => true,
            _ => false,
        }
    }
}

impl From<LinkError> for AttemptError {
    fn from(e: LinkError) -> Self {
        match e {
            LinkError::Handshake(HandshakeError::Confirmation) => AttemptError::Auth,
            other => AttemptError::Link(other),
        }
    }
}

enum StreamEnd {
    UserClosed,
    HostClosed,
    PathLost(String),
}

pub async fn run(ctx: ViewerContext, mut commands: mpsc::Receiver<ViewerCommand>) {
    let emit = |state: SessionState, transport: Option<LinkKind>, reason: Option<String>| {
        ctx.ui.event(UiEvent::Session {
            role: SessionRole::Viewer,
            state,
            peer: Some(ctx.host_id.to_string()),
            transport,
            reason,
        });
    };
    emit(SessionState::Connecting, None, None);

    let rng = SystemRandom::new();
    let mut failures = 0u32;
    let final_reason = loop {
        // `attempt` observes the cancel token itself so it can say Bye.
        let attempt = attempt(&ctx, &rng, &mut commands, &emit).await;
        let reason = match attempt {
            Ok(StreamEnd::UserClosed) => break None,
            Ok(StreamEnd::HostClosed) => break Some("host ended the session".to_owned()),
            Ok(StreamEnd::PathLost(why)) => {
                // We were connected: reset the retry budget.
                failures = 0;
                why
            }
            Err(e) if e.is_final() => break Some(e.to_string()),
            Err(e) => e.to_string(),
        };
        failures += 1;
        let backoff = backoff_for(failures);
        // Attempts are counted for the log and the UI, never as a limit: only a
        // final error (wrong password, host rejection) or the user ends this.
        warn!(%reason, attempt = failures, ?backoff, "viewer reconnecting");
        emit(SessionState::Reconnecting, None, Some(reason));
        tokio::select! {
            _ = ctx.cancel.cancelled() => break None,
            _ = sleep(backoff) => {}
            cmd = commands.recv() => if matches!(cmd, None | Some(ViewerCommand::Disconnect)) { break None },
        }
    };
    emit(SessionState::Ended, None, final_reason);
}

/// Wait before reconnect attempt N (1-based). It doubles to a ceiling and stays
/// there: past ten seconds a user has already decided whether to wait, and
/// retrying forever is the point rather than a limit to avoid.
fn backoff_for(attempt: u32) -> Duration {
    Duration::from_millis(500 * 2u64.pow(attempt.clamp(1, 6) - 1)).min(MAX_BACKOFF)
}

fn new_session_id(rng: &SystemRandom) -> Option<SessionId> {
    let mut b = [0u8; 16];
    rng.fill(&mut b).ok()?;
    Some(SessionId::from_random(b))
}

async fn send_peer(ctx: &ViewerContext, session: &SessionId, signal: &PeerSignal) -> Result<(), AttemptError> {
    let payload = encode_binary(signal).map_err(|_| AttemptError::Signaling)?;
    ctx.signaling
        .send(ClientMessage::Signal { to: ctx.host_id.clone(), session_id: session.clone(), payload: Bytes(payload) })
        .await
        .map_err(|_| AttemptError::Signaling)
}

async fn attempt(
    ctx: &ViewerContext,
    rng: &SystemRandom,
    commands: &mut mpsc::Receiver<ViewerCommand>,
    emit: &impl Fn(SessionState, Option<LinkKind>, Option<String>),
) -> Result<StreamEnd, AttemptError> {
    let session = new_session_id(rng).ok_or(AttemptError::Handshake(HandshakeError::Rng))?;
    let mut route = ctx.router.register(session.clone());

    let connecting = async {
        let sockets = network::bind_udp(ctx.udp_port).await.map_err(|_| AttemptError::Unreachable)?;
        let candidates = network::gather_candidates(&sockets, &ctx.stun, rng).await;
        let caps = Capabilities {
            codecs: ctx.codecs.clone(),
            max_width: 7680,
            max_height: 4320,
            max_fps: 120,
            relay_audio: true,
        };
        let (hs, offer) = ViewerHandshake::start(
            rng,
            session.clone(),
            ctx.viewer_id.clone(),
            ctx.host_id.clone(),
            &ctx.password,
            candidates,
            caps,
        )
        .map_err(AttemptError::Handshake)?;
        send_peer(ctx, &session, &PeerSignal::Offer(offer)).await?;

        let answer: Answer = timeout(ANSWER_WAIT, async {
            loop {
                match route.inbox.recv().await {
                    Some(SessionInbox::Peer { from, signal }) if from == ctx.host_id => match signal {
                        PeerSignal::Answer(a) => return Ok(a),
                        PeerSignal::Reject(remoti_proto::peer::RejectReason::AuthFailed) => {
                            return Err(AttemptError::Auth);
                        }
                        PeerSignal::Reject(r) => return Err(AttemptError::Rejected(r)),
                        PeerSignal::Bye => return Err(AttemptError::NoAnswer),
                        PeerSignal::Offer(_) => continue,
                    },
                    Some(SessionInbox::PeerUnavailable) => return Err(AttemptError::HostOffline),
                    Some(other) => debug!(?other, "ignoring signal before answer"),
                    None => return Err(AttemptError::Signaling),
                }
            }
        })
        .await
        .map_err(|_| AttemptError::NoAnswer)??;

        let secrets = Arc::new(hs.finish(&answer).map_err(|e| match e {
            HandshakeError::Pake => AttemptError::Auth,
            other => AttemptError::Handshake(other),
        })?);
        let mut cert = [0u8; 32];
        cert.copy_from_slice(answer.cert_sha256.as_slice());

        // Direct gets a bounded phase. A network where direct cannot work used
        // to spend the whole window before the relay was even considered, so
        // the viewer sat on a spinner; handing over early shows a picture
        // sooner and costs a working direct path nothing.
        let direct_budget = if ctx.force_relay { Duration::ZERO } else { DIRECT_PHASE.min(QUIC_WAIT) };
        let direct_started = Instant::now();
        let direct = if direct_budget.is_zero() {
            Err(network::NetworkError::Unreachable)
        } else {
            network::connect_viewer(sockets, &answer.candidates, cert, direct_budget).await
        };
        let direct_ms = direct_started.elapsed().as_millis() as u64;
        let relay_started = Instant::now();
        let raw = match direct {
            Ok(link) => {
                info!(path = "direct", direct_ms, "transport chosen");
                link
            }
            Err(e) => {
                info!(
                    error = %e,
                    path = "relay",
                    direct_ms,
                    "direct QUIC did not come up within its phase; requesting the relay"
                );
                ctx.signaling
                    .send(ClientMessage::AllocateRelay { session_id: session.clone(), peer: ctx.host_id.clone() })
                    .await
                    .map_err(|_| AttemptError::Signaling)?;
                let (url, token) = timeout(RELAY_WAIT, async {
                    loop {
                        match route.inbox.recv().await {
                            Some(SessionInbox::Relay { url, token }) => return Ok((url, token)),
                            Some(SessionInbox::PeerUnavailable) => return Err(AttemptError::HostOffline),
                            Some(SessionInbox::Peer { signal: PeerSignal::Bye, .. }) => {
                                return Err(AttemptError::Unreachable);
                            }
                            Some(_) => continue,
                            None => return Err(AttemptError::Signaling),
                        }
                    }
                })
                .await
                .map_err(|_| AttemptError::Unreachable)??;
                let link = relay::connect(&url, &token, RELAY_WAIT).await?;
                info!(
                    path = "relay",
                    direct_ms,
                    relay_ms = relay_started.elapsed().as_millis() as u64,
                    "transport chosen"
                );
                link
            }
        };

        match SecureLink::establish(raw, secrets, CONFIRM_WAIT).await {
            Ok(link) => Ok(link),
            Err(e) => {
                // The host rejects a bad password via signaling right after
                // closing the link; give that verdict a moment to arrive.
                let verdict = timeout(Duration::from_secs(2), async {
                    loop {
                        match route.inbox.recv().await {
                            Some(SessionInbox::Peer { signal: PeerSignal::Reject(r), .. }) => return Some(r),
                            Some(_) => continue,
                            None => return None,
                        }
                    }
                })
                .await;
                match verdict {
                    Ok(Some(remoti_proto::peer::RejectReason::AuthFailed)) => Err(AttemptError::Auth),
                    Ok(Some(r)) => Err(AttemptError::Rejected(r)),
                    _ => Err(e.into()),
                }
            }
        }
    };
    let link = tokio::select! {
        _ = ctx.cancel.cancelled() => return Ok(StreamEnd::UserClosed),
        r = connecting => r?,
    };
    info!(transport = ?link.kind, "viewer session secured");
    emit(SessionState::Connected, Some(link.kind), None);
    let end = stream_loop(ctx, &mut route, commands, link).await;
    if matches!(end, StreamEnd::UserClosed) {
        let _ = send_peer(ctx, &session, &PeerSignal::Bye).await;
    }
    Ok(end)
}

/// Rolling one-second view of what the receiver saw: how long each frame took
/// to cross, and how evenly they arrived.
#[derive(Default)]
struct LatencyWindow {
    one_way: Vec<f32>,
    gaps: Vec<f32>,
    frames: u32,
    started: Option<Instant>,
}

struct ArrivalLine {
    fps: u32,
    p50: f32,
    p95: f32,
    gap_p95: f32,
}

impl LatencyWindow {
    fn note(&mut self, sent_us: u64, previous: Option<Instant>) {
        let now = Instant::now();
        self.started.get_or_insert(now);
        self.frames += 1;
        if let Some(prev) = previous {
            self.gaps.push(now.duration_since(prev).as_secs_f32() * 1000.0);
        }
        if sent_us > 0 {
            // Both clocks are wall clocks: the sender stamps on the way out, the
            // receiver reads on the way in, so this is transport plus any queue
            // between them. A negative value means a clock step, not a packet
            // from the future.
            let now_us = crate::transport::epoch_micros();
            if now_us >= sent_us {
                let ms = (now_us - sent_us) as f32 / 1000.0;
                if ms < 60_000.0 {
                    self.one_way.push(ms);
                }
            }
        }
    }

    fn take(&mut self) -> Option<ArrivalLine> {
        let started = self.started.take()?;
        let secs = started.elapsed().as_secs_f32().max(0.001);
        let fps = (self.frames as f32 / secs).round() as u32;
        let percentile = |v: &mut Vec<f32>, q: f32| -> f32 {
            if v.is_empty() {
                return 0.0;
            }
            v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            v[((v.len() as f32 - 1.0) * q) as usize]
        };
        let line = ArrivalLine {
            fps,
            p50: percentile(&mut self.one_way, 0.5),
            p95: percentile(&mut self.one_way, 0.95),
            gap_p95: percentile(&mut self.gaps, 0.95),
        };
        self.one_way.clear();
        self.gaps.clear();
        self.frames = 0;
        Some(line)
    }
}

async fn stream_loop(
    ctx: &ViewerContext,
    route: &mut crate::router::Route,
    commands: &mut mpsc::Receiver<ViewerCommand>,
    mut link: SecureLink,
) -> StreamEnd {
    let started = Instant::now();
    let mut codec = VideoCodec::H264;
    let mut highest_seq: Option<u64> = None;
    // Latency budget, receiver half: how long a frame took to arrive after it
    // left the host, and how evenly arrivals are spaced.
    let mut arrival = LatencyWindow::default();
    let mut ui_drops = 0u32;
    let mut report = (0u32, 0u16);
    let mut last_keyframe_request: Option<Instant> = None;
    let mut last_rx = Instant::now();
    let mut frame_seen: Option<Instant> = None;
    let mut last_report = Instant::now();
    let mut rtt = Duration::ZERO;
    let mut ping = interval(Duration::from_secs(1));
    let mut reports = interval(Duration::from_millis(500));
    let mut nonce = 0u64;
    // Playback is created on demand: a viewer that never asked for audio must
    // not open an output device, and a mute in the middle of a session must not
    // destroy the player's timeline.
    let mut audio_enabled = *ctx.audio_enabled.borrow();
    let mut audio_enabled_rx = ctx.audio_enabled.clone();
    let mut audio_tx: Option<mpsc::Sender<AudioFrame>> = None;
    let mut audio_trouble: Option<String> = None;
    let mut audio_last_packet: Option<Instant> = None;
    let mut audio_reported = (audio_enabled, false, None::<String>);
    ctx.ui.event(UiEvent::Audio { role: SessionRole::Viewer, enabled: audio_enabled, capturing: false, reason: None });
    // Clipboard: applied whatever the host sends, but only sent while the host
    // has granted control, so a viewer cannot push into a host that revoked it.
    let clip_gate = Arc::new(std::sync::Mutex::new(crate::clipboard::Gate::default()));
    let clip_allowed = Arc::new(std::sync::atomic::AtomicBool::new(false));
    // One scope per session attempt: a reconnect starts a new session, and the
    // previous watcher must not keep polling the pasteboard with a dead link.
    let clipboard_session = crate::clipboard::session_scope(&ctx.cancel);
    if let Err(e) = crate::clipboard::spawn_watcher(
        link.sender.clone(),
        clipboard_session.token(),
        clip_gate.clone(),
        clip_allowed.clone(),
        ctx.ui.clone(),
        SessionRole::Viewer,
    ) {
        debug!(error = %e, "clipboard watcher did not start");
    }

    // Files ride their own streams; the control channel below keeps carrying
    // input and clipboard while a transfer is in flight.
    let files = link.take_files().map(|streams| {
        let manager =
            FileManager::new(streams, SessionRole::Viewer, ctx.ui.clone(), link.sender.clone(), ctx.file_dir.clone());
        manager.start(Some(ctx.file_commands.clone()));
        manager
    });
    if files.is_none() {
        debug!("this transport cannot carry files; transfers will be refused");
    }

    let mut bytes_window = 0u64;
    let mut frames_window = 0u32;
    let mut window_start = Instant::now();

    let request_keyframe = |link: &SecureLink, last: &mut Option<Instant>| {
        if last.is_none_or(|t| t.elapsed() >= KEYFRAME_REQUEST_GAP) {
            *last = Some(Instant::now());
            let sender = link.sender.clone();
            tokio::spawn(async move {
                let _ = sender.send(&WireMessage::KeyframeRequest).await;
            });
        }
    };

    let end = loop {
        tokio::select! {
            _ = ctx.cancel.cancelled() => break StreamEnd::UserClosed,
            msg = link.recv() => {
                let msg = match msg {
                    Ok(m) => m,
                    Err(LinkError::Closed) => break StreamEnd::PathLost("connection lost".into()),
                    Err(e) => break StreamEnd::PathLost(e.to_string()),
                };
                last_rx = Instant::now();
                match msg {
                    WireMessage::AudioFrame(f) => {
                        if !audio_enabled {
                            continue;
                        }
                        if audio_tx.is_none() {
                            match spawn_audio_player(ctx.ui.clone(), ctx.cancel.clone()) {
                                Ok(tx) => {
                                    audio_tx = Some(tx);
                                    audio_trouble = None;
                                }
                                Err(e) => {
                                    audio_enabled = false;
                                    audio_trouble = Some(e);
                                }
                            }
                        }
                        // Dropped rather than queued when the player is behind:
                        // late audio is worse than silence.
                        if let Some(tx) = &audio_tx {
                            audio_last_packet = Some(Instant::now());
                            let _ = tx.try_send(f);
                        }
                    }
                    WireMessage::VideoFrame(f) => {
                        arrival.note(f.sent_us, frame_seen.replace(Instant::now()));
                        // Frames on independent streams can arrive out of order.
                        // H.264 P-frames depend on their predecessor, so a late or
                        // missing frame means: drop/deliver, then resync on a keyframe.
                        if let Some(h) = highest_seq {
                            if f.seq <= h && !f.keyframe {
                                request_keyframe(&link, &mut last_keyframe_request);
                                continue;
                            }
                            if f.seq > h + 1 && !f.keyframe {
                                request_keyframe(&link, &mut last_keyframe_request);
                            }
                        }
                        highest_seq = Some(highest_seq.map_or(f.seq, |h| h.max(f.seq)));
                        bytes_window += f.data.len() as u64;
                        frames_window += 1;
                        let pkt = VideoPacket {
                            pts_us: f.pts_us,
                            seq: f.seq as u32,
                            keyframe: f.keyframe,
                            codec,
                            data: f.data.into_vec(),
                        };
                        if !ctx.ui.video(pkt) {
                            ui_drops += 1;
                            request_keyframe(&link, &mut last_keyframe_request);
                        }
                    }
                    WireMessage::StreamConfig { codec: c, width, height, fps } => {
                        codec = c;
                        ctx.ui.event(UiEvent::VideoConfig { codec: webcodecs_codec(c), width, height, fps });
                    }
                    WireMessage::FileCancel { id } => {
                        if let Some(files) = &files {
                            files.peer_cancelled(id);
                        }
                    }
                    WireMessage::ControlPermission { allowed } => {
                        clip_allowed.store(allowed, std::sync::atomic::Ordering::Relaxed);
                        ctx.ui.event(UiEvent::Control { allowed });
                    }
                    WireMessage::Clipboard { text } => {
                        if !crate::clipboard::accept_incoming(&text) {
                            // Refuse before touching the pasteboard: the peer
                            // does not get to decide how much we hold.
                            warn!(bytes = text.len(), "oversized clipboard ignored");
                            continue;
                        }
                        tracing::debug!(bytes = text.len(), "clipboard received");
                        crate::clipboard::platform::write_text(&text);
                        if let Ok(mut gate) = clip_gate.lock() {
                            gate.mark_applied(&text);
                        }
                        ctx.ui.event(UiEvent::Clipboard {
                            role: SessionRole::Viewer,
                            direction: ClipboardDirection::Received,
                            bytes: text.len() as u32,
                        });
                    }
                    WireMessage::Ping { nonce, sent_us } => {
                        if link.sender.send(&WireMessage::Pong { nonce, sent_us }).await.is_err() {
                            break StreamEnd::PathLost("send failed".into());
                        }
                    }
                    WireMessage::Pong { sent_us, .. } => {
                        let now_us = started.elapsed().as_micros() as u64;
                        rtt = Duration::from_micros(now_us.saturating_sub(sent_us));
                    }
                    WireMessage::Bye { reason } => {
                        info!(%reason, "host closed the session");
                        break StreamEnd::HostClosed;
                    }
                    other => debug!(?other, "unexpected message from host"),
                }
            }
            changed = audio_enabled_rx.changed() => {
                if changed.is_err() {
                    continue;
                }
                audio_enabled = *audio_enabled_rx.borrow_and_update();
                if !audio_enabled {
                    // Dropping the sender ends the playout task, so muting is
                    // silent immediately instead of draining a buffer.
                    audio_tx = None;
                    audio_last_packet = None;
                }
            }
            cmd = commands.recv() => match cmd {
                Some(ViewerCommand::Input(ev)) => {
                    if link.sender.send(&WireMessage::Input(ev)).await.is_err() {
                        break StreamEnd::PathLost("send failed".into());
                    }
                }
                Some(ViewerCommand::RequestKeyframe) => request_keyframe(&link, &mut last_keyframe_request),
                Some(ViewerCommand::Report { frames_dropped, decode_queue }) => {
                    report = (report.0.saturating_add(frames_dropped), decode_queue);
                    if frames_dropped > 0 {
                        request_keyframe(&link, &mut last_keyframe_request);
                    }
                }
                Some(ViewerCommand::Disconnect) | None => break StreamEnd::UserClosed,
            },
            signal = route.inbox.recv() => match signal {
                Some(SessionInbox::Peer { signal: PeerSignal::Bye, .. }) => break StreamEnd::HostClosed,
                Some(_) => {}
                None => break StreamEnd::PathLost("signaling closed".into()),
            },
            _ = ping.tick() => {
                if last_rx.elapsed() > PEER_SILENCE {
                    break StreamEnd::PathLost("peer silent".into());
                }
                if last_report.elapsed() >= Duration::from_secs(1) {
                    if let Some(line) = arrival.take() {
                        info!(
                            fps = line.fps,
                            one_way_ms_p50 = line.p50,
                            one_way_ms_p95 = line.p95,
                            gap_ms_p95 = line.gap_p95,
                            "video arrival"
                        );
                    }
                    last_report = Instant::now();
                }
                nonce += 1;
                let sent_us = started.elapsed().as_micros() as u64;
                if link.sender.send(&WireMessage::Ping { nonce, sent_us }).await.is_err() {
                    break StreamEnd::PathLost("send failed".into());
                }
                let secs = window_start.elapsed().as_secs_f64().max(0.001);
                let stats = *link.stats.borrow();
                ctx.ui.event(UiEvent::Stats {
                    role: SessionRole::Viewer,
                    // The viewer reports what arrives; only the host knows what
                    // it chose to scale.
                    scale_percent: None,
                    bitrate_bps: (bytes_window as f64 * 8.0 / secs) as u32,
                    fps: (f64::from(frames_window) / secs).round() as u16,
                    rtt_ms: rtt.max(stats.rtt).as_millis() as u32,
                    loss: stats.loss,
                    transport: link.kind,
                });
                bytes_window = 0;
                frames_window = 0;
                window_start = Instant::now();
            }
            _ = reports.tick() => {
                // Report audio from what arrived, not from the switch, so a
                // silent stream never reads as "playing".
                let capturing = audio_last_packet.is_some_and(|t| t.elapsed() < Duration::from_millis(1500));
                let state = (audio_enabled, capturing, audio_trouble.clone());
                if state != audio_reported {
                    audio_reported = state.clone();
                    ctx.ui.event(UiEvent::Audio {
                        role: SessionRole::Viewer,
                        enabled: state.0,
                        capturing: state.1,
                        reason: state.2,
                    });
                }
                let msg = WireMessage::ReceiverReport {
                    highest_seq: highest_seq.unwrap_or(0),
                    frames_dropped: std::mem::take(&mut report.0) + std::mem::take(&mut ui_drops),
                    decode_queue: report.1,
                };
                if link.sender.send(&msg).await.is_err() {
                    break StreamEnd::PathLost("send failed".into());
                }
            }
        }
    };
    if let Some(files) = &files {
        files.shutdown();
    }
    if matches!(end, StreamEnd::UserClosed) {
        let _ = timeout(
            Duration::from_millis(300),
            link.sender.send(&WireMessage::Bye { reason: "viewer disconnected".into() }),
        )
        .await;
    }
    link.shutdown().await;
    end
}

/// Decodes incoming audio and writes it to the default output device on a
/// 20 ms clock. Returns the channel the receive loop feeds.
fn spawn_audio_player(ui: UiSink, cancel: CancellationToken) -> Result<mpsc::Sender<AudioFrame>, String> {
    let playback = match crate::audio::device::playback(audio::AUDIO_CHANNELS) {
        Ok(p) => p,
        Err(e) => {
            warn!(error = %e, "audio playback unavailable");
            return Err(e.to_string());
        }
    };
    let mut player = match audio::Player::new(audio::AUDIO_CHANNELS, 3, 8) {
        Ok(p) => p,
        Err(e) => return Err(e.to_string()),
    };

    let (tx, mut rx) = mpsc::channel::<AudioFrame>(16);
    let _ = &ui;
    tokio::spawn(async move {
        let start = Instant::now();
        // Host clock minus local clock, fixed at the first packet so playout
        // follows the sender's timeline rather than the arrival pattern.
        let mut offset: Option<i64> = None;
        let mut tick = interval(Duration::from_millis(audio::FRAME_MS as u64));
        let mut out = Vec::new();
        // One-way delay from the host's stamp to local arrival, and the reserve
        // that has to drain before a frame is audible.
        let mut worst_one_way_us = 0i64;
        let mut played = 0u64;
        let mut report = Instant::now();
        loop {
            tokio::select! {
                _ = cancel.cancelled() => return,
                frame = rx.recv() => {
                    let Some(frame) = frame else { return };
                    let local_us = start.elapsed().as_micros() as i64;
                    let offset = *offset.get_or_insert(local_us - frame.pts_us as i64);
                    worst_one_way_us = worst_one_way_us.max(local_us - offset - frame.pts_us as i64);
                    if let Err(e) = player.push_packet(frame.pts_us, frame.data.as_slice()) {
                        debug!(error = %e, "audio decode failed");
                    }
                }
                _ = tick.tick() => {
                    let local_us = start.elapsed().as_micros() as i64;
                    let now_host = (local_us - offset.unwrap_or(0)).max(0) as u64;
                    match player.tick(now_host, &mut out) {
                        Ok(audio::Playout::Idle) => {}
                        Ok(_) => {
                            played += 1;
                            if let Err(e) = playback.write(&out) {
                                debug!(error = %e, "audio write failed");
                            }
                        }
                        Err(e) => debug!(error = %e, "audio playout failed"),
                    }
                    if report.elapsed() >= Duration::from_secs(1) {
                        let stats = player.stats();
                        info!(
                            played,
                            concealed = stats.concealed,
                            late = stats.dropped_late,
                            excess = stats.dropped_excess,
                            reserve = player.depth(),
                            one_way_ms = worst_one_way_us as f64 / 1000.0,
                            // Frames held before a frame is audible, in ms.
                            reserve_ms = player.depth() as u64 * audio::FRAME_MS as u64,
                            "audio playout"
                        );
                        worst_one_way_us = 0;
                        report = Instant::now();
                    }
                }
            }
        }
    });
    Ok(tx)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The host's own protection must not read as a verdict to its user: a rate
    /// limit refills, so the viewer retries; only a rejection that a retry
    /// cannot fix ends the session.
    #[test]
    fn a_rate_limit_is_a_retry_not_a_verdict() {
        use remoti_proto::peer::RejectReason;
        assert!(!AttemptError::Rejected(RejectReason::RateLimited).is_final());
        assert!(!AttemptError::Rejected(RejectReason::Busy).is_final());
        assert!(AttemptError::Rejected(RejectReason::AuthFailed).is_final());
        assert!(AttemptError::Rejected(RejectReason::Declined).is_final());
        assert!(AttemptError::Auth.is_final());
    }

    /// The ladder doubles to a ceiling and then stays: an outage that lasts
    /// minutes must not push the next attempt further out than ten seconds.
    #[test]
    fn reconnect_backoff_grows_to_a_ceiling() {
        assert_eq!(backoff_for(1), Duration::from_millis(500));
        assert_eq!(backoff_for(2), Duration::from_secs(1));
        assert_eq!(backoff_for(4), Duration::from_secs(4));
        assert_eq!(backoff_for(5), Duration::from_secs(8));
        assert_eq!(backoff_for(6), MAX_BACKOFF);
        assert_eq!(backoff_for(500), MAX_BACKOFF);
    }
}
