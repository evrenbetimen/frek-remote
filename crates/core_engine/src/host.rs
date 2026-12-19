//! Host side of a session: answer the viewer's offer, bring up QUIC (or the
//! relay fallback), then stream the screen and apply sanitized input.

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

use remoti_proto::bytes::Bytes;
use remoti_proto::encode_binary;
use remoti_proto::input::InputEvent;
use remoti_proto::peer::{Offer, PeerSignal, RejectReason, VideoCodec};
use remoti_proto::signaling::{ClientMessage, DeviceId, SessionId};
use remoti_proto::wire::{AudioFrame, VideoFrame, WireMessage};
use ring::rand::SystemRandom;
use tokio::sync::{mpsc, watch};
use tokio::time::{interval, timeout};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::audio;
use crate::capture::CaptureBackend;
use crate::congestion::{RateConfig, RateController, RateSample};
use crate::encoder::{self, CodecPreference};
use crate::file_transfer::{FileCommand, FileManager};
use crate::handshake::{self, HandshakeError};
use crate::input::{InputInjector, InputPolicy, InputSanitizer, RetryingInjector, SafeEvent};
use crate::ipc::{ClipboardDirection, SessionRole, SessionState, UiEvent, UiSink};
use crate::network::{self, HostCertificate};
use crate::relay;
use crate::router::{Route, SessionInbox};
use crate::signaling::SignalingSender;
use crate::stream::{self, StreamOutput, StreamParams};
use crate::transport::{LinkError, LinkKind, SecureLink, SecureSender, VideoSend};

const QUIC_WAIT: Duration = Duration::from_secs(8);
const RELAY_WAIT: Duration = Duration::from_secs(12);
const CONFIRM_WAIT: Duration = Duration::from_secs(5);
const CONTROL_TICK: Duration = Duration::from_millis(250);
const PEER_SILENCE: Duration = Duration::from_secs(10);

pub struct HostContext {
    pub host_id: DeviceId,
    pub password: String,
    pub signaling: SignalingSender,
    pub ui: UiSink,
    pub stun: Vec<String>,
    pub udp_port: u16,
    pub capture: CaptureBackend,
    pub codec: CodecPreference,
    pub rate: RateConfig,
    /// Start the session with audio enabled. Capture is attached either way so
    /// `host.setAudio` can turn sending on later; only sending is gated.
    pub audio: bool,
    /// Whether the viewer said it can take audio as records on the relay
    /// tunnel. A viewer that predates it closes the tunnel on the unknown tag.
    pub peer_relay_audio: bool,
    pub audio_enabled: watch::Receiver<bool>,
    pub allow_control: watch::Receiver<bool>,
    /// Display to capture; `None` means the primary one.
    pub display: watch::Receiver<Option<u32>>,
    /// Where files offered by the viewer are stored on this machine.
    pub file_dir: std::path::PathBuf,
    /// Shell-driven file transfers for the live session. Shared across sessions
    /// so a `host.sendFile` issued between sessions still lands.
    pub file_commands: Arc<tokio::sync::Mutex<mpsc::Receiver<FileCommand>>>,
    pub cancel: CancellationToken,
}

#[derive(Debug)]
pub enum HostOutcome {
    Ended,
    /// Wrong password (or tampering); counts towards the lockout.
    AuthFailed,
}

pub async fn run(ctx: HostContext, mut route: Route, viewer: DeviceId, offer: Offer) -> HostOutcome {
    let session = route.id.clone();
    let emit = |state: SessionState, transport: Option<LinkKind>, reason: Option<String>| {
        ctx.ui.event(UiEvent::Session {
            role: SessionRole::Host,
            state,
            peer: Some(viewer.to_string()),
            transport,
            reason,
        });
    };
    emit(SessionState::Connecting, None, None);

    let established = tokio::select! {
        _ = ctx.cancel.cancelled() => Err(SessionError::Cancelled),
        r = establish(&ctx, &mut route, &viewer, &offer) => r,
    };
    let result = match established {
        Ok((link, codec)) => {
            emit(SessionState::Connected, Some(link.kind), None);
            // The stream loop watches the cancel token itself so it can say Bye.
            stream_loop(&ctx, &mut route, link, codec).await
        }
        Err(e) => Err(e),
    };
    if !matches!(result, Err(SessionError::Auth)) {
        let _ = send_peer(&ctx.signaling, &viewer, &session, &PeerSignal::Bye).await;
    }
    match result {
        Ok(()) | Err(SessionError::Cancelled) => {
            emit(SessionState::Ended, None, None);
            HostOutcome::Ended
        }
        Err(SessionError::Auth) => {
            warn!(%viewer, "viewer failed password authentication");
            // Tell the viewer explicitly so it stops retrying with a bad password.
            let _ = send_peer(&ctx.signaling, &viewer, &session, &PeerSignal::Reject(RejectReason::AuthFailed)).await;
            emit(SessionState::Ended, None, Some("authentication failed".into()));
            HostOutcome::AuthFailed
        }
        Err(e) => {
            warn!(%viewer, error = %e, "host session ended with error");
            // A permission failure is a different thing from a capture bug: say
            // so in a code the shell can show, not only in the session reason.
            if let SessionError::Capture(message) = &e
                && crate::capture::probe::is_permission_denied(message)
            {
                ctx.ui.event(UiEvent::Error { code: "capture_permission", message: message.clone() });
            }
            emit(SessionState::Ended, None, Some(e.to_string()));
            HostOutcome::Ended
        }
    }
}

#[derive(Debug, thiserror::Error)]
enum SessionError {
    #[error("cancelled")]
    Cancelled,
    #[error("authentication failed")]
    Auth,
    #[error("no video codec in common with the viewer")]
    NoCommonCodec,
    #[error("handshake: {0}")]
    Handshake(HandshakeError),
    #[error("network: {0}")]
    Network(#[from] network::NetworkError),
    #[error("relay: {0}")]
    Relay(#[from] relay::RelayError),
    #[error("link: {0}")]
    Link(LinkError),
    #[error("viewer unreachable over udp and tcp")]
    Unreachable,
    #[error("capture: {0}")]
    Capture(String),
    #[error("signaling unavailable")]
    Signaling,
}

impl From<LinkError> for SessionError {
    fn from(e: LinkError) -> Self {
        match e {
            LinkError::Handshake(HandshakeError::Confirmation) => SessionError::Auth,
            other => SessionError::Link(other),
        }
    }
}

impl From<HandshakeError> for SessionError {
    fn from(e: HandshakeError) -> Self {
        match e {
            HandshakeError::Pake | HandshakeError::Confirmation => SessionError::Auth,
            other => SessionError::Handshake(other),
        }
    }
}

async fn send_peer(
    sig: &SignalingSender,
    to: &DeviceId,
    session: &SessionId,
    signal: &PeerSignal,
) -> Result<(), SessionError> {
    let payload = encode_binary(signal).map_err(|_| SessionError::Signaling)?;
    sig.send(ClientMessage::Signal { to: to.clone(), session_id: session.clone(), payload: Bytes(payload) })
        .await
        .map_err(|_| SessionError::Signaling)
}

async fn establish(
    ctx: &HostContext,
    route: &mut Route,
    viewer: &DeviceId,
    offer: &Offer,
) -> Result<(SecureLink, VideoCodec), SessionError> {
    let session = route.id.clone();
    let Some(codec) = encoder::negotiate(ctx.codec, &offer.capabilities.codecs) else {
        let _ = send_peer(&ctx.signaling, viewer, &session, &PeerSignal::Reject(RejectReason::NoCommonCodec)).await;
        return Err(SessionError::NoCommonCodec);
    };
    info!(?codec, "negotiated video codec");
    let rng = SystemRandom::new();
    let sockets = network::bind_udp(ctx.udp_port).await?;
    let candidates = network::gather_candidates(&sockets, &ctx.stun, &rng).await;
    debug!(?candidates, "host candidates");
    let cert = HostCertificate::generate()?;
    let (answer, secrets) = match handshake::host_respond(
        &rng,
        &session,
        &ctx.host_id,
        &ctx.password,
        offer,
        candidates,
        cert.sha256,
        codec,
    ) {
        Ok(v) => v,
        Err(HandshakeError::Version(v)) => {
            let _ =
                send_peer(&ctx.signaling, viewer, &session, &PeerSignal::Reject(RejectReason::VersionMismatch)).await;
            return Err(SessionError::Handshake(HandshakeError::Version(v)));
        }
        Err(e) => return Err(e.into()),
    };
    let secrets = Arc::new(secrets);
    // Start listening before the answer goes out: the viewer dials the instant
    // it has the candidates, and a packet that arrives at a closed port makes
    // the kernel answer with ICMP unreachable, killing that dial.
    let quic = network::QuicHost::new(sockets, &cert, &offer.candidates)?;
    send_peer(&ctx.signaling, viewer, &session, &PeerSignal::Answer(answer)).await?;

    // Race direct QUIC against a relay allocation the viewer may request.
    let raw = tokio::select! {
        r = quic.accept(QUIC_WAIT) => match r {
            Ok(link) => link,
            Err(e) => {
                info!(error = %e, "direct path failed; waiting for relay");
                wait_relay(route).await?
            }
        },
        r = wait_relay(route) => r?,
    };
    let link = match SecureLink::establish(raw, secrets, CONFIRM_WAIT).await {
        Ok(l) => l,
        // A viewer that completes SPAKE2 but never proves the password is
        // treated as a failed guess, so stalling cannot dodge the lockout.
        Err(LinkError::ConfirmTimeout | LinkError::Unconfirmed) => return Err(SessionError::Auth),
        Err(e) => return Err(e.into()),
    };
    info!(transport = ?link.kind, "host session secured");
    Ok((link, codec))
}

async fn wait_relay(route: &mut Route) -> Result<crate::transport::RawLink, SessionError> {
    let deadline = Instant::now() + QUIC_WAIT + RELAY_WAIT;
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match timeout(left, route.inbox.recv()).await {
            Ok(Some(SessionInbox::Relay { url, token })) => return Ok(relay::connect(&url, &token, RELAY_WAIT).await?),
            Ok(Some(SessionInbox::Peer { signal: PeerSignal::Bye, .. })) => return Err(SessionError::Cancelled),
            Ok(Some(other)) => debug!(?other, "ignoring signal while connecting"),
            Ok(None) => return Err(SessionError::Cancelled),
            Err(_) => return Err(SessionError::Unreachable),
        }
    }
}

fn spawn_injector(ui: UiSink) -> (std::sync::mpsc::SyncSender<SafeEvent>, Option<String>) {
    let (tx, rx) = std::sync::mpsc::sync_channel::<SafeEvent>(512);
    let (mut injector, err): (Box<dyn InputInjector>, Option<String>) = match crate::input::native() {
        Ok(i) => (i, None),
        Err(e) => {
            // The permission can be granted while the session is running; keep
            // trying and tell the UI as soon as injection starts working.
            let ready_ui = ui.clone();
            let on_ready: Box<dyn FnOnce() + Send> = Box::new(move || {
                ready_ui.event(UiEvent::InputAvailable { available: true, reason: None });
            });
            (Box::new(RetryingInjector::new(Some(on_ready))), Some(e.to_string()))
        }
    };
    let spawned = std::thread::Builder::new().name("remoti-input".into()).spawn(move || {
        let mut failures = 0u32;
        while let Ok(ev) = rx.recv() {
            if let Err(e) = injector.inject(&ev) {
                failures += 1;
                // Log the first failures, then every 100th, to avoid log floods.
                if failures <= 3 || failures % 100 == 0 {
                    warn!(error = %e, failures, "input injection failed");
                }
            }
        }
    });
    match spawned {
        Ok(_) => (tx, err),
        Err(e) => {
            let (dead_tx, _) = std::sync::mpsc::sync_channel(1);
            (dead_tx, Some(format!("input thread: {e}")))
        }
    }
}

fn forward(tx: &std::sync::mpsc::SyncSender<SafeEvent>, events: Vec<SafeEvent>) {
    for ev in events {
        if let Err(e) = tx.try_send(ev) {
            debug!(error = %e, "input queue full; event dropped");
        }
    }
}

async fn stream_loop(
    ctx: &HostContext,
    route: &mut Route,
    mut link: SecureLink,
    codec: VideoCodec,
) -> Result<(), SessionError> {
    let mut allow = ctx.allow_control.clone();
    let initially_allowed = *allow.borrow_and_update();
    let mut sanitizer =
        InputSanitizer::new(InputPolicy { allow_control: initially_allowed, ..InputPolicy::default() }, Instant::now());
    let (input_tx, input_err) = spawn_injector(ctx.ui.clone());
    if let Some(reason) = input_err {
        ctx.ui.event(UiEvent::Error { code: "input_unavailable", message: reason.clone() });
        ctx.ui.event(UiEvent::InputAvailable { available: false, reason: Some(reason) });
    } else {
        ctx.ui.event(UiEvent::InputAvailable { available: true, reason: None });
    }

    let now = Instant::now();
    let mut controller = RateController::new(ctx.rate, now);
    // Resolution is the last dial the rate controller cannot turn on its own.
    let mut advisor = crate::quality::ScaleAdvisor::new();
    let initial = controller.current();
    let mut params = StreamParams::new(initial.bitrate_bps, initial.fps);
    let (frames_tx, mut frames_rx) = mpsc::channel(stream::OUTPUT_QUEUE);
    // One origin for the whole session: audio and video share it so the viewer
    // can line them up without guessing.
    let session_origin = Instant::now();
    // Audio is attached whenever the capture backend supports it, because
    // ScreenCaptureKit has to be configured before the stream starts; the
    // switch below decides whether any of it leaves the machine.
    let mut display = crate::capture::resolve_display(ctx.display.borrow().to_owned());
    let (capture_thread, audio_chunks) = stream::spawn(ctx.capture, codec, params.clone(), frames_tx, true, display)
        .map_err(|e| SessionError::Capture(e.to_string()))?;

    link.sender.send(&WireMessage::ControlPermission { allowed: initially_allowed }).await?;

    // Audio rides the relay as records on the tunnel, but only for a viewer
    // that said it understands them: an older viewer treats an unknown channel
    // tag as fatal and would lose the whole session, sound included.
    let relay_carries_audio = link.kind != LinkKind::Relay || ctx.peer_relay_audio;

    // Audio state is announced from what the sender actually does, never from
    // the switch alone.
    match audio_chunks {
        Some(_) if !relay_carries_audio => {
            warn!("this viewer cannot take audio over the relay; sending none");
            ctx.ui.event(UiEvent::Audio {
                role: SessionRole::Host,
                enabled: false,
                capturing: false,
                reason: Some("this viewer cannot take audio over the relay".into()),
            });
        }
        Some(chunks) => spawn_audio_sender(
            ctx.ui.clone(),
            link.sender.clone(),
            chunks,
            session_origin,
            ctx.audio_enabled.clone(),
            *ctx.audio_enabled.borrow(),
        ),
        None => {
            // The capture backend could not attach audio (no v6 SCK, no
            // permission, or a platform without a backend yet).
            warn!("audio requested but the capture backend produced none");
            ctx.ui.event(UiEvent::Audio {
                role: SessionRole::Host,
                enabled: false,
                capturing: false,
                reason: Some("audio capture is not available in this backend".into()),
            });
        }
    }

    // Clipboard: the host is the authority on its own clipboard, so its side
    // always sends; whatever the viewer sends is applied locally.
    let clip_gate = Arc::new(std::sync::Mutex::new(crate::clipboard::Gate::default()));
    let clip_allowed = Arc::new(std::sync::atomic::AtomicBool::new(true));
    // Scoped to this session: when the loop below returns, for any reason, the
    // watcher stops instead of outliving the link it was sending on.
    let clipboard_session = crate::clipboard::session_scope(&ctx.cancel);
    if let Err(e) = crate::clipboard::spawn_watcher(
        link.sender.clone(),
        clipboard_session.token(),
        clip_gate.clone(),
        clip_allowed,
        ctx.ui.clone(),
        SessionRole::Host,
    ) {
        debug!(error = %e, "clipboard watcher did not start");
    }

    // Files: the session's own manager, on its own streams. It is started after
    // the link exists because the streams belong to the transport, never to the
    // control channel that carries input.
    let files = link.take_files().map(|streams| {
        let manager =
            FileManager::new(streams, SessionRole::Host, ctx.ui.clone(), link.sender.clone(), ctx.file_dir.clone());
        manager.start(Some(ctx.file_commands.clone()));
        manager
    });
    if files.is_none() {
        debug!("this transport cannot carry files; transfers will be refused");
    }

    let mut tick = interval(CONTROL_TICK);
    let mut seq = 0u64;
    let mut video_wait_ms = 0.0f64;
    let mut video_frames = 0u32;
    let mut tick_at = Instant::now();
    let mut last_report = (0u32, 0u16);
    let mut link_drops = 0u32;
    let mut last_rx = Instant::now();
    let mut ping_rtt = Duration::ZERO;
    let mut ping_nonce = 0u64;
    let mut ticks = 0u64;
    let mut sent_bytes = 0u64;
    let session_start = Instant::now();

    let mut display_rx = ctx.display.clone();
    let result: Result<(), SessionError> = loop {
        tokio::select! {
            _ = ctx.cancel.cancelled() => break Ok(()),
            // Switching display restarts capture: a different resolution means a
            // new encoder, and the viewer needs a keyframe before it can decode
            // the first frame of the new stream.
            _ = display_rx.changed() => {
                let wanted = crate::capture::resolve_display(display_rx.borrow().to_owned());
                if wanted == display {
                    // Already capturing it, or the requested id resolved to the
                    // primary display it is already on. Answer anyway: the
                    // shell waits on this event to know the selection did not
                    // move, instead of showing "switching" forever.
                    ctx.ui.event(UiEvent::Displays {
                        displays: display_list(),
                        selected: display.unwrap_or_default(),
                    });
                    continue;
                }
                info!(?wanted, "switching captured display");
                // Start the new capture before stopping the old one. Stopping
                // first means a failed switch ends the session with no frames
                // to fall back to; this way the current display keeps
                // streaming and the shell is told the selection stayed put.
                let next = StreamParams::new(
                    params.bitrate_bps.load(Ordering::Relaxed),
                    params.fps.load(Ordering::Relaxed),
                );
                let (tx, rx) = mpsc::channel(stream::OUTPUT_QUEUE);
                match stream::spawn(ctx.capture, codec, next.clone(), tx, true, wanted) {
                    Ok(_) => {
                        params.stop.store(true, Ordering::Relaxed);
                        frames_rx = rx;
                        params = next;
                        display = wanted;
                        params.request_keyframe();
                        ctx.ui.event(UiEvent::Displays {
                            displays: display_list(),
                            selected: wanted.unwrap_or_default(),
                        });
                    }
                    Err(e) => {
                        warn!(error = %e, "could not open the selected display; keeping the current one");
                        ctx.ui.event(UiEvent::Displays {
                            displays: display_list(),
                            selected: display.unwrap_or_default(),
                        });
                    }
                }
            }
            out = frames_rx.recv() => match out {
                Some(StreamOutput::Frame { pts_us, keyframe, data, ready_at }) => {
                    sent_bytes += data.len() as u64;
                    // How long the encoded frame waited for this loop: the
                    // encode queue is one of the stages a latency budget has to
                    // name separately from capture and transport.
                    video_wait_ms += ready_at.elapsed().as_secs_f64() * 1000.0;
                    video_frames += 1;
                    let frame = VideoFrame {
                        seq,
                        pts_us,
                        sent_us: crate::transport::epoch_micros(),
                        keyframe,
                        data: Bytes(data),
                    };
                    seq += 1;
                    if link.sender.try_send_video(frame)? == VideoSend::Dropped {
                        link_drops += 1;
                        params.request_keyframe();
                    }
                }
                Some(StreamOutput::Config { codec, width, height }) => {
                    let fps = params.fps.load(Ordering::Relaxed);
                    link.sender.send(&WireMessage::StreamConfig { codec, width, height, fps }).await?;
                }
                Some(StreamOutput::Fatal(msg)) => break Err(SessionError::Capture(msg)),
                None => break Err(SessionError::Capture("capture thread exited".into())),
            },
            msg = link.recv() => {
                let msg = match msg {
                    Ok(m) => m,
                    Err(LinkError::Closed) => break Ok(()),
                    Err(e) => break Err(e.into()),
                };
                last_rx = Instant::now();
                match msg {
                    WireMessage::Input(ev) => forward(&input_tx, sanitizer.process(ev, Instant::now())),
                    WireMessage::KeyframeRequest => params.request_keyframe(),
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
                            role: SessionRole::Host,
                            direction: ClipboardDirection::Received,
                            bytes: text.len() as u32,
                        });
                    }
                    WireMessage::FileCancel { id } => {
                        if let Some(files) = &files {
                            files.peer_cancelled(id);
                        }
                    }
                    WireMessage::ReceiverReport { frames_dropped, decode_queue, .. } => last_report = (frames_dropped, decode_queue),
                    WireMessage::Ping { nonce, sent_us } => link.sender.send(&WireMessage::Pong { nonce, sent_us }).await?,
                    WireMessage::Pong { sent_us, .. } => {
                        let now_us = session_start.elapsed().as_micros() as u64;
                        ping_rtt = Duration::from_micros(now_us.saturating_sub(sent_us));
                    }
                    WireMessage::Bye { reason } => {
                        info!(%reason, "viewer closed the session");
                        break Ok(());
                    }
                    other => debug!(?other, "unexpected message from viewer"),
                }
            }
            changed = allow.changed() => {
                if changed.is_err() { break Ok(()) }
                let allowed = *allow.borrow_and_update();
                forward(&input_tx, sanitizer.set_allow_control(allowed));
                link.sender.send(&WireMessage::ControlPermission { allowed }).await?;
            }
            signal = route.inbox.recv() => match signal {
                Some(SessionInbox::Peer { signal: PeerSignal::Bye, .. }) | None => break Ok(()),
                Some(other) => debug!(?other, "ignoring signal during session"),
            },
            _ = tick.tick() => {
                ticks += 1;
                if last_rx.elapsed() > PEER_SILENCE {
                    break Err(SessionError::Link(LinkError::Closed));
                }
                if video_frames > 0 && tick_at.elapsed() >= Duration::from_secs(1) {
                    let secs = tick_at.elapsed().as_secs_f64();
                    info!(
                        fps = (f64::from(video_frames) / secs).round() as u32,
                        queue_ms = video_wait_ms / f64::from(video_frames.max(1)),
                        drops = link_drops,
                        "video sent"
                    );
                    video_frames = 0;
                    video_wait_ms = 0.0;
                    tick_at = Instant::now();
                }
                if ticks % 4 == 0 {
                    ping_nonce += 1;
                    let sent_us = session_start.elapsed().as_micros() as u64;
                    link.sender.send(&WireMessage::Ping { nonce: ping_nonce, sent_us }).await?;
                }
                let stats = *link.stats.borrow();
                let source_drops = params.source_drops.swap(0, Ordering::Relaxed) as u32;
                let sample = RateSample {
                    rtt: stats.rtt.max(ping_rtt),
                    loss: stats.loss,
                    video_backlog: stats.video_backlog,
                    frames_dropped: std::mem::take(&mut link_drops) + source_drops + std::mem::take(&mut last_report.0),
                    decode_queue: last_report.1,
                    sent_bps: (std::mem::take(&mut sent_bytes) as f64 * 8.0 / CONTROL_TICK.as_secs_f64()) as u32,
                };
                if let Some(d) = controller.on_sample(sample, Instant::now()) {
                    debug!(bitrate = d.bitrate_bps, fps = d.fps, "rate update");
                    params.bitrate_bps.store(d.bitrate_bps, Ordering::Relaxed);
                    params.fps.store(d.fps, Ordering::Relaxed);
                }
                let decision = controller.current();
                let (native_w, native_h) = (
                    params.native_width.load(Ordering::Relaxed),
                    params.native_height.load(Ordering::Relaxed),
                );
                if native_w > 0 && native_h > 0
                    && let Some(factor) =
                        advisor.observe(decision.bitrate_bps, decision.fps, native_w, native_h, Instant::now())
                {
                    // A new size means a keyframe and a decoder restart; the
                    // pipeline reports the new dimensions itself.
                    info!(factor, native_w, native_h, bitrate = decision.bitrate_bps, "scaling capture for the link");
                    params.scale.store(factor, Ordering::Relaxed);
                    params.request_keyframe();
                }
                if video_frames > 0 && tick_at.elapsed() >= Duration::from_secs(1) {
                    let secs = tick_at.elapsed().as_secs_f64();
                    info!(
                        fps = (f64::from(video_frames) / secs).round() as u32,
                        queue_ms = video_wait_ms / f64::from(video_frames.max(1)),
                        drops = link_drops,
                        "video sent"
                    );
                    video_frames = 0;
                    video_wait_ms = 0.0;
                    tick_at = Instant::now();
                }
                if ticks % 4 == 0 {
                    let d = decision;
                    let factor = params.scale.load(Ordering::Relaxed).max(1);
                    ctx.ui.event(UiEvent::Stats {
                        role: SessionRole::Host,
                        scale_percent: Some(100 / factor),
                        bitrate_bps: d.bitrate_bps,
                        fps: d.fps,
                        rtt_ms: sample.rtt.as_millis() as u32,
                        loss: sample.loss,
                        transport: link.kind,
                    });
                }
            }
        }
    };

    // Teardown: stop capture, release any held keys/buttons, say goodbye.
    if let Some(files) = &files {
        // In-flight transfers die with the session; a half-written file is
        // deleted by the receive path, never left looking finished.
        files.shutdown();
    }
    params.stop.store(true, Ordering::Relaxed);
    forward(&input_tx, sanitizer.process(InputEvent::ReleaseAll, Instant::now()));
    let _ =
        timeout(Duration::from_millis(300), link.sender.send(&WireMessage::Bye { reason: "host ended".into() })).await;
    drop(frames_rx);
    if tokio::task::spawn_blocking(move || capture_thread.join()).await.is_err() {
        warn!("capture thread join failed");
    }
    link.shutdown().await;
    result
}

/// Encodes captured audio and hands packets to the link from a dedicated
/// thread: capture callbacks must never wait on the QUIC send path.
fn spawn_audio_sender(
    ui: UiSink,
    sender: SecureSender,
    chunks: crate::audio::device::AudioChunks,
    origin: Instant,
    enabled: watch::Receiver<bool>,
    initially_enabled: bool,
) {
    ui.event(UiEvent::Audio { role: SessionRole::Host, enabled: initially_enabled, capturing: false, reason: None });
    let spawned = std::thread::Builder::new().name("audio-send".into()).spawn(move || {
        let mut packetizer = match audio::Packetizer::new(audio::SAMPLE_RATE, audio::AUDIO_CHANNELS, 0) {
            Ok(p) => p,
            Err(e) => {
                ui.event(UiEvent::Audio {
                    role: SessionRole::Host,
                    enabled: false,
                    capturing: false,
                    reason: Some(e.to_string()),
                });
                return;
            }
        };
        let mut on = *enabled.borrow();
        let mut enabled = enabled;
        let mut live = false;
        let mut last_sent = Instant::now();
        let mut packets = Vec::new();
        let mut seq = 0u64;
        // Where this stream sits on the session timeline: the packetizer's own
        // spacing is preserved, just shifted onto the shared origin.
        let base_pts_us = origin.elapsed().as_micros() as u64;
        let mut window = (Instant::now(), 0u64, 0usize);
        loop {
            // A switch change takes effect immediately; chunks keep draining so
            // a disabled stream never builds a backlog.
            if enabled.has_changed().unwrap_or(false) {
                on = *enabled.borrow_and_update();
                if !on {
                    live = false;
                }
                ui.event(UiEvent::Audio { role: SessionRole::Host, enabled: on, capturing: false, reason: None });
            }
            let chunk = match chunks.recv_timeout(Duration::from_millis(200)) {
                Ok(Ok(chunk)) => chunk,
                Ok(Err(e)) => {
                    warn!(error = %e, "audio capture stopped");
                    ui.event(UiEvent::Audio {
                        role: SessionRole::Host,
                        enabled: false,
                        capturing: false,
                        reason: Some(e.to_string()),
                    });
                    return;
                }
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    if live && last_sent.elapsed() > Duration::from_secs(2) {
                        live = false;
                        ui.event(UiEvent::Audio {
                            role: SessionRole::Host,
                            enabled: on,
                            capturing: false,
                            reason: Some("audio capture stalled".into()),
                        });
                    }
                    continue;
                }
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => return,
            };
            if !on {
                continue;
            }
            last_sent = Instant::now();
            if let Err(e) = packetizer.push(&chunk, &mut packets) {
                warn!(error = %e, "audio encode failed");
                continue;
            }
            for (_, pts_us, data) in packets.drain(..) {
                // Evenly spaced by the packetizer, then shifted onto the origin
                // that video also uses.
                let pts_us = base_pts_us + pts_us;
                window.1 += 1;
                window.2 += data.len();
                let frame = AudioFrame { seq, pts_us, data: Bytes(data) };
                seq += 1;
                match sender.try_send_audio(frame) {
                    Ok(VideoSend::Queued) => {
                        if !live {
                            live = true;
                            ui.event(UiEvent::Audio {
                                role: SessionRole::Host,
                                enabled: on,
                                capturing: true,
                                reason: None,
                            });
                        }
                    }
                    Ok(VideoSend::Dropped) => debug!("audio queue full; frame dropped"),
                    Err(_) => return,
                }
            }
            let elapsed = window.0.elapsed();
            if elapsed >= Duration::from_secs(1) {
                let secs = elapsed.as_secs_f64();
                info!(
                    packets = window.1,
                    bytes = window.2,
                    kbps = (window.2 as f64 * 8.0) / secs / 1000.0,
                    "audio sent"
                );
                window = (Instant::now(), 0, 0);
            }
        }
    });
    if let Err(e) = spawned {
        warn!(error = %e, "could not start the audio thread");
    }
}

/// The display list in the shape the UI event expects.
fn display_list() -> Vec<crate::ipc::DisplayInfo> {
    crate::capture::list_displays()
        .into_iter()
        .map(|d| crate::ipc::DisplayInfo {
            id: d.id,
            name: d.name,
            width: d.width,
            height: d.height,
            primary: d.primary,
        })
        .collect()
}
