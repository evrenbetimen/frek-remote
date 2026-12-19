//! Agent event loop: owns signaling, routes peer signals, and supervises the
//! host and viewer session tasks on behalf of the UI.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use remoti_proto::bytes::Bytes;
use remoti_proto::decode_binary;
use remoti_proto::peer::{PeerSignal, RejectReason, VideoCodec};
use remoti_proto::signaling::{ClientMessage, DeviceId, SessionId};
use ring::rand::SystemRandom;
use tokio::sync::{mpsc, watch};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::capture::{self, CaptureBackend};
use crate::congestion::RateConfig;
use crate::encoder::CodecPreference;
use crate::file_transfer::{self, FileCommand};
use crate::handshake;
use crate::host::{self, HostContext, HostOutcome};
use crate::identity::{self, DeviceIdentity};
use crate::input;
use crate::ipc::{SessionRole, UiCommand, UiEvent, UiSink};
use crate::preauth::PreAuthLimiter;
use crate::router::{Router, SessionInbox};
use crate::signaling::{SignalingClient, SignalingEvent, SignalingSender};
use crate::viewer::{self, ViewerCommand, ViewerContext};

/// Failed password attempts before the one-time password is rotated.
const MAX_AUTH_FAILURES: u32 = 5;

#[derive(Debug, Clone)]
pub struct AgentConfig {
    pub signaling_url: String,
    /// STUN servers used in addition to those advertised by signaling.
    pub stun: Vec<String>,
    pub udp_port: u16,
    pub capture: CaptureBackend,
    /// Host-side codec preference; negotiated against the viewer's decoders.
    pub codec: CodecPreference,
    pub rate: RateConfig,
    pub data_dir: Option<PathBuf>,
    pub ephemeral_identity: bool,
    pub force_relay: bool,
    /// Carry system audio. Off by default: it needs a permission grant on
    /// macOS and costs bandwidth, so enabling it is a deliberate act.
    pub audio: bool,
    /// Where received files are stored; `~/Downloads/Frek Remote` when unset.
    pub file_dir: Option<PathBuf>,
}

/// A role's file transfer commands, plus the receiver the session tasks take.
struct FileOutbox {
    send: mpsc::Sender<FileCommand>,
    receive: Arc<tokio::sync::Mutex<mpsc::Receiver<FileCommand>>>,
}

impl FileOutbox {
    fn new() -> Self {
        let (send, receive) = mpsc::channel(8);
        Self { send, receive: Arc::new(tokio::sync::Mutex::new(receive)) }
    }

    fn to(&self, cmd: FileCommand) {
        if self.send.try_send(cmd).is_err() {
            debug!("file command queue full or no session; command dropped");
        }
    }
}

struct HostState {
    password: String,
    failures: u32,
    allow_control: watch::Sender<bool>,
    /// Which display to capture; `None` follows the primary one.
    display: watch::Sender<Option<u32>>,
    audio: watch::Sender<bool>,
    files: FileOutbox,
    active: Option<ActiveHostSession>,
    cancel: CancellationToken,
}

struct ActiveHostSession {
    session: SessionId,
    viewer: DeviceId,
    cancel: CancellationToken,
}

struct ViewerState {
    commands: mpsc::Sender<ViewerCommand>,
    audio: watch::Sender<bool>,
    files: FileOutbox,
    cancel: CancellationToken,
}

struct Agent {
    cfg: AgentConfig,
    rng: SystemRandom,
    device_id: DeviceId,
    signaling: SignalingSender,
    router: Router,
    ui: UiSink,
    stun: Vec<String>,
    host: Option<HostState>,
    viewer: Option<ViewerState>,
    host_reports: mpsc::Sender<(SessionId, HostOutcome)>,
    /// Budget for the work a stranger can make this machine do before proving
    /// anything: see [`crate::preauth`].
    preauth: PreAuthLimiter,
    /// Tickets handed out for handshakes still running, by session. Released
    /// when that session reports back, and expired if it never does.
    preauth_tickets: HashMap<SessionId, (crate::preauth::Ticket, Instant)>,
}

pub async fn run(
    cfg: AgentConfig,
    ui: UiSink,
    mut commands: mpsc::Receiver<UiCommand>,
    cancel: CancellationToken,
) -> anyhow::Result<()> {
    let rng = SystemRandom::new();
    let identity = if cfg.ephemeral_identity {
        DeviceIdentity::ephemeral(&rng)?
    } else {
        let dir = cfg.data_dir.clone().unwrap_or_else(identity::default_data_dir);
        DeviceIdentity::load_or_create(&dir, &rng)?
    };
    let identity = Arc::new(identity);
    info!(device_id = %identity.device_id(), "agent identity ready");
    ui.event(UiEvent::Ready { version: env!("CARGO_PKG_VERSION"), platform: std::env::consts::OS });

    let SignalingClient { sender, mut events } =
        SignalingClient::spawn(cfg.signaling_url.clone(), identity.clone(), cancel.child_token());
    let (host_reports, mut reports) = mpsc::channel(16);
    let mut agent = Agent {
        stun: cfg.stun.clone(),
        cfg,
        rng,
        device_id: identity.device_id().clone(),
        signaling: sender,
        router: Router::default(),
        ui,
        host: None,
        viewer: None,
        host_reports,
        preauth: PreAuthLimiter::new(),
        preauth_tickets: HashMap::new(),
    };

    loop {
        tokio::select! {
            _ = cancel.cancelled() => break,
            cmd = commands.recv() => match cmd {
                None | Some(UiCommand::Shutdown) => break,
                Some(cmd) => agent.on_command(cmd),
            },
            ev = events.recv() => match ev {
                Some(ev) => agent.on_signaling(ev).await,
                None => break,
            },
            Some((session, outcome)) = reports.recv() => agent.on_host_report(session, outcome),
        }
    }
    agent.stop_host();
    agent.stop_viewer();
    info!("agent stopped");
    Ok(())
}

impl Agent {
    fn error(&self, code: &'static str, message: impl Into<String>) {
        self.ui.event(UiEvent::Error { code, message: message.into() });
    }

    fn on_command(&mut self, cmd: UiCommand) {
        match cmd {
            UiCommand::HostStart { allow_control } => self.start_host(allow_control),
            UiCommand::HostStop => {
                self.stop_host();
                self.ui.event(UiEvent::HostStopped);
            }
            UiCommand::HostRotatePassword => self.rotate_password(),
            UiCommand::HostSetControl { allowed } => {
                if let Some(h) = &self.host {
                    h.allow_control.send_replace(allowed);
                }
            }
            UiCommand::HostSelectDisplay { id } => {
                if let Some(h) = &self.host {
                    // Announce the list on every change so the shell can show
                    // what a selection resolved to (a vanished display falls
                    // back to the primary one).
                    h.display.send_replace(Some(id));
                }
            }
            UiCommand::HostSetAudio { enabled } => {
                if let Some(h) = &self.host {
                    h.audio.send_replace(enabled);
                    // With no viewer connected the stream loop is not running,
                    // so acknowledge the stored setting here; otherwise the
                    // switch would look ignored until someone joins.
                    if h.active.is_none() {
                        self.ui.event(UiEvent::Audio {
                            role: SessionRole::Host,
                            enabled,
                            capturing: false,
                            reason: None,
                        });
                    }
                }
            }
            UiCommand::ViewerSetAudio { enabled } => {
                if let Some(v) = &self.viewer {
                    v.audio.send_replace(enabled);
                }
            }
            UiCommand::ViewerConnect { device_id, password, codecs } => self.start_viewer(device_id, password, codecs),
            UiCommand::ViewerDisconnect => self.stop_viewer(),
            UiCommand::ViewerInput { event } => self.to_viewer(ViewerCommand::Input(event)),
            UiCommand::ViewerRequestKeyframe => self.to_viewer(ViewerCommand::RequestKeyframe),
            UiCommand::ViewerReport { frames_dropped, decode_queue } => {
                self.to_viewer(ViewerCommand::Report { frames_dropped, decode_queue })
            }
            UiCommand::HostSendFile { path } => {
                if let Some(h) = &self.host {
                    h.files.to(FileCommand::Send(PathBuf::from(path)));
                } else {
                    self.error("file_offer", "dosya göndermek için önce yayın başlatılmalı");
                }
            }
            UiCommand::ViewerSendFile { path } => {
                if let Some(v) = &self.viewer {
                    v.files.to(FileCommand::Send(PathBuf::from(path)));
                } else {
                    self.error("file_offer", "dosya göndermek için önce bir oturuma bağlanılmalı");
                }
            }
            UiCommand::FileCancel { id, role } => {
                // Names are per session: a shell that knows which role owns the
                // transfer says so; without a role both are asked and the one
                // that does not know the id does nothing.
                if role != Some(SessionRole::Viewer)
                    && let Some(h) = &self.host
                {
                    h.files.to(FileCommand::Cancel(id));
                }
                if role != Some(SessionRole::Host)
                    && let Some(v) = &self.viewer
                {
                    v.files.to(FileCommand::Cancel(id));
                }
            }
            UiCommand::CaptureProbe => self.probe_capture(),
            UiCommand::PermissionsCheck => self.report_permissions(),
            UiCommand::PermissionsRequest => {
                capture::request_permission();
                // Accessibility is a separate TCC decision that a shell cannot
                // raise by itself, so the core prompts for it here.
                input::request_permission();
                self.report_permissions();
            }
            UiCommand::Shutdown => {}
        }
    }

    /// Answers the shell's capture.probe without blocking the agent loop, and
    /// always answers: the capture API can block for seconds on a permission
    /// prompt, so the probe runs on a blocking thread with its own budget and a
    /// timeout is reported as a reason rather than as silence.
    fn probe_capture(&self) {
        let ui = self.ui.clone();
        let backend = self.cfg.capture;
        let display = self.host.as_ref().and_then(|h| *h.display.borrow());
        tokio::spawn(async move {
            let probe = tokio::task::spawn_blocking(move || crate::capture::probe::probe(backend, display));
            let answer = tokio::time::timeout(
                crate::capture::probe::PROBE_BUDGET + std::time::Duration::from_millis(500),
                probe,
            )
            .await;
            let event = match answer {
                Ok(Ok(crate::capture::probe::ProbeOutcome::Ok { width, height })) => {
                    UiEvent::CaptureProbe { ok: true, width: Some(width), height: Some(height), reason: None }
                }
                Ok(Ok(crate::capture::probe::ProbeOutcome::Failed { reason })) => {
                    UiEvent::CaptureProbe { ok: false, width: None, height: None, reason: Some(reason) }
                }
                Ok(Err(e)) => UiEvent::CaptureProbe {
                    ok: false,
                    width: None,
                    height: None,
                    reason: Some(format!("probe task failed: {e}")),
                },
                Err(_) => UiEvent::CaptureProbe {
                    ok: false,
                    width: None,
                    height: None,
                    reason: Some("capture did not answer within its budget".to_string()),
                },
            };
            ui.event(event);
        });
    }

    fn report_permissions(&self) {
        self.ui
            .event(UiEvent::Permissions { screen: capture::permission_granted(), input: input::permission_granted() });
    }

    fn to_viewer(&self, cmd: ViewerCommand) {
        if let Some(v) = &self.viewer
            && v.commands.try_send(cmd).is_err()
        {
            debug!("viewer command queue full; command dropped");
        }
    }

    /// Where received files go: the configured directory, or the default one
    /// under Downloads. Created on the first received file.
    fn file_dir(&self) -> PathBuf {
        self.cfg.file_dir.clone().unwrap_or_else(file_transfer::default_dir)
    }

    fn new_password(&self) -> Option<String> {
        match handshake::generate_password(&self.rng) {
            Ok(p) => Some(p),
            Err(e) => {
                self.error("rng", e.to_string());
                None
            }
        }
    }

    fn start_host(&mut self, allow_control: bool) {
        if let Some(h) = &self.host {
            h.allow_control.send_replace(allow_control);
            self.ui.event(UiEvent::HostReady { device_id: self.device_id.to_string(), password: h.password.clone() });
            return;
        }
        let Some(password) = self.new_password() else { return };
        let (allow_tx, _) = watch::channel(allow_control);
        let (audio_tx, _) = watch::channel(self.cfg.audio);
        let (display_tx, _) = watch::channel(None);
        self.ui.event(UiEvent::HostReady { device_id: self.device_id.to_string(), password: password.clone() });
        // Tell the shell what it can offer before anyone asks.
        let displays = crate::capture::list_displays();
        let selected = crate::capture::default_display().unwrap_or_default();
        self.ui.event(UiEvent::Displays {
            displays: displays
                .into_iter()
                .map(|d| crate::ipc::DisplayInfo {
                    id: d.id,
                    name: d.name,
                    width: d.width,
                    height: d.height,
                    primary: d.primary,
                })
                .collect(),
            selected,
        });
        self.host = Some(HostState {
            password,
            failures: 0,
            allow_control: allow_tx,
            audio: audio_tx,
            display: display_tx,
            files: FileOutbox::new(),
            active: None,
            cancel: CancellationToken::new(),
        });
    }

    fn stop_host(&mut self) {
        if let Some(h) = self.host.take() {
            h.cancel.cancel();
        }
    }

    fn rotate_password(&mut self) {
        let Some(password) = self.new_password() else { return };
        if let Some(h) = &mut self.host {
            h.password = password.clone();
            h.failures = 0;
            self.ui.event(UiEvent::HostReady { device_id: self.device_id.to_string(), password });
        }
    }

    fn start_viewer(&mut self, device_id: String, password: String, codecs: Vec<VideoCodec>) {
        self.stop_viewer();
        let host_id = match DeviceId::try_from(device_id) {
            Ok(id) => id,
            Err(e) => return self.error("invalid_device_id", e),
        };
        if host_id == self.device_id {
            return self.error("invalid_device_id", "cannot connect to this device itself");
        }
        if handshake::normalize_password(&password).is_empty() {
            return self.error("invalid_password", "password is empty");
        }
        let (tx, rx) = mpsc::channel(256);
        let (audio_tx, audio_rx) = watch::channel(self.cfg.audio);
        let files = FileOutbox::new();
        let cancel = CancellationToken::new();
        let ctx = ViewerContext {
            viewer_id: self.device_id.clone(),
            host_id,
            password,
            signaling: self.signaling.clone(),
            router: self.router.clone(),
            ui: self.ui.clone(),
            stun: self.stun.clone(),
            udp_port: 0,
            force_relay: self.cfg.force_relay,
            audio: self.cfg.audio,
            audio_enabled: audio_rx,
            codecs,
            file_dir: self.file_dir(),
            file_commands: files.receive.clone(),
            cancel: cancel.clone(),
        };
        tokio::spawn(viewer::run(ctx, rx));
        self.viewer = Some(ViewerState { commands: tx, audio: audio_tx, files, cancel });
    }

    fn stop_viewer(&mut self) {
        if let Some(v) = self.viewer.take() {
            // Graceful first (sends Bye), then hard cancel as a backstop.
            let _ = v.commands.try_send(ViewerCommand::Disconnect);
            let cancel = v.cancel;
            tokio::spawn(async move {
                tokio::time::sleep(std::time::Duration::from_millis(500)).await;
                cancel.cancel();
            });
        }
    }

    /// A handshake that never reports back must not hold capacity forever: a
    /// hung task would otherwise look like a permanently busy machine.
    fn release_stale_tickets(&mut self) {
        const EXPIRY: std::time::Duration = std::time::Duration::from_secs(90);
        let now = Instant::now();
        let stale: Vec<SessionId> = self
            .preauth_tickets
            .iter()
            .filter(|(_, (_, at))| now.duration_since(*at) > EXPIRY)
            .map(|(id, _)| id.clone())
            .collect();
        for id in stale {
            if let Some((ticket, _)) = self.preauth_tickets.remove(&id) {
                warn!(session = %id, "handshake ticket expired without a report");
                self.preauth.release(ticket);
            }
        }
    }

    fn on_host_report(&mut self, session: SessionId, outcome: HostOutcome) {
        if let Some((ticket, _)) = self.preauth_tickets.remove(&session) {
            self.preauth.release(ticket);
        }
        let Some(h) = &mut self.host else { return };
        if h.active.as_ref().is_some_and(|a| a.session == session) {
            h.active = None;
        }
        if let HostOutcome::AuthFailed = outcome {
            h.failures += 1;
            if h.failures >= MAX_AUTH_FAILURES {
                warn!(failures = h.failures, "too many failed attempts; rotating password");
                self.rotate_password();
            }
        }
    }

    async fn on_signaling(&mut self, ev: SignalingEvent) {
        match ev {
            SignalingEvent::Connected { device_id, stun } => {
                let mut merged = self.cfg.stun.clone();
                merged.extend(stun.into_iter().filter(|s| !self.cfg.stun.contains(s)));
                self.stun = merged;
                self.ui.event(UiEvent::Signaling {
                    connected: true,
                    device_id: Some(device_id.to_string()),
                    reason: None,
                });
            }
            SignalingEvent::Disconnected { reason } => {
                self.ui.event(UiEvent::Signaling { connected: false, device_id: None, reason: Some(reason) });
            }
            SignalingEvent::Signal { from, session_id, payload } => {
                let signal: PeerSignal = match decode_binary(payload.as_slice()) {
                    Ok(s) => s,
                    Err(e) => return debug!(%from, error = %e, "undecodable peer signal"),
                };
                if let PeerSignal::Offer(offer) = signal {
                    if !self.router.contains(&session_id) {
                        self.on_offer(from, session_id, offer).await;
                    }
                    return;
                }
                if !self.router.deliver(&session_id, SessionInbox::Peer { from, signal }) {
                    debug!(session = %session_id, "signal for unknown session");
                }
            }
            SignalingEvent::RelayAllocated { session_id, url, token } => {
                self.router.deliver(&session_id, SessionInbox::Relay { url, token });
            }
            SignalingEvent::PeerUnavailable { session_id, .. } => {
                self.router.deliver(&session_id, SessionInbox::PeerUnavailable);
            }
            SignalingEvent::ServerError { code, message } => {
                warn!(?code, %message, "signaling error");
                self.error("signaling", message);
            }
        }
    }

    async fn reject(&self, to: DeviceId, session: SessionId, reason: RejectReason) {
        let Ok(payload) = remoti_proto::encode_binary(&PeerSignal::Reject(reason)) else { return };
        let msg = ClientMessage::Signal { to, session_id: session, payload: Bytes(payload) };
        if self.signaling.send(msg).await.is_err() {
            debug!("could not send reject: signaling closed");
        }
    }

    async fn on_offer(&mut self, from: DeviceId, session: SessionId, offer: remoti_proto::peer::Offer) {
        self.release_stale_tickets();
        let Some(h) = &mut self.host else {
            return self.reject(from, session, RejectReason::Declined).await;
        };
        if offer.viewer != from {
            // The signaling server authenticated `from`; the offer must agree.
            return self.reject(from, session, RejectReason::Declined).await;
        }
        // Everything below costs a key exchange, a socket and a QUIC endpoint.
        // Admit first, and say why when we do not.
        let ticket = match self.preauth.admit(from.as_str(), Instant::now()) {
            Ok(ticket) => ticket,
            Err(refusal) => {
                warn!(viewer = %from, reason = refusal.reason(), "refused a handshake before it started");
                return self.reject(from, session, RejectReason::RateLimited).await;
            }
        };
        self.preauth_tickets.insert(session.clone(), (ticket, Instant::now()));
        if let Some(active) = &h.active {
            if active.viewer != from {
                return self.reject(from, session, RejectReason::Busy).await;
            }
            // Same viewer reconnecting (path change, crash): the old session is
            // stale, so replace it instead of locking the viewer out.
            info!(viewer = %from, "viewer reconnected; replacing its previous session");
            active.cancel.cancel();
            h.active = None;
        }
        let cancel = h.cancel.child_token();
        let file_dir = self.cfg.file_dir.clone().unwrap_or_else(file_transfer::default_dir);
        let ctx = HostContext {
            host_id: self.device_id.clone(),
            password: h.password.clone(),
            signaling: self.signaling.clone(),
            ui: self.ui.clone(),
            stun: self.stun.clone(),
            udp_port: self.cfg.udp_port,
            capture: self.cfg.capture,
            codec: self.cfg.codec,
            rate: self.cfg.rate,
            audio: self.cfg.audio,
            peer_relay_audio: offer.capabilities.relay_audio,
            audio_enabled: h.audio.subscribe(),
            allow_control: h.allow_control.subscribe(),
            display: h.display.subscribe(),
            file_dir,
            file_commands: h.files.receive.clone(),
            cancel: cancel.clone(),
        };
        h.active = Some(ActiveHostSession { session: session.clone(), viewer: from.clone(), cancel });
        let route = self.router.register(session.clone());
        let reports = self.host_reports.clone();
        info!(viewer = %from, session = %session, "incoming session");
        tokio::spawn(async move {
            let outcome = host::run(ctx, route, from, offer).await;
            let _ = reports.send((session, outcome)).await;
        });
    }
}
