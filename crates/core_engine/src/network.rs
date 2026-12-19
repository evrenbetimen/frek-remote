//! Direct peer-to-peer QUIC transport (quinn + rustls/ring).
//!
//! * Candidate gathering: local interface address + STUN server-reflexive
//!   address, discovered on the *same* UDP socket QUIC later uses so the NAT
//!   mapping is reused. The socket is dual-stack where the OS allows it, so one
//!   NAT pinhole serves both families and IPv6-first networks (IPv4 CGNAT,
//!   IPv6-only mobile) get a direct path instead of the TCP relay.
//! * Hole punching: both peers spray small UDP probes at each other's
//!   candidates from a clone of that socket while QUIC handshakes run.
//!   Candidate addresses arrive over signaling, which is not authenticated
//!   until key confirmation, so they are filtered and bounded ([`MAX_CANDIDATES`])
//!   before a single packet is sent.
//! * Authentication: the host's QUIC certificate is ephemeral and self-signed;
//!   the viewer pins its SHA-256, which is bound into the E2EE handshake
//!   transcript (see [`crate::handshake`]).
//! * Streams: one bidirectional control stream (length-prefixed records) plus
//!   one unidirectional stream per video frame, so a lost packet never blocks
//!   newer frames behind it (no head-of-line blocking across frames).

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket as StdUdpSocket};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use futures_util::Stream;
use futures_util::StreamExt as _;
use futures_util::future::join_all;
use futures_util::stream::{self, FuturesUnordered};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{Connection, Endpoint, RecvStream, SendStream, TransportConfig, VarInt};
use remoti_proto::MAX_MESSAGE_BYTES;
use remoti_proto::peer::{Candidate, CandidateKind, Family};
use remoti_proto::stun;
use remoti_proto::wire::Channel;
use ring::digest::{SHA256, digest};
use ring::rand::{SecureRandom as _, SystemRandom};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use socket2::{Domain, Protocol as SocketProtocol, Socket, Type};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::time::{interval, sleep, timeout};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::crypto::RECORD_OVERHEAD;
use crate::transport::{FLUSH_TIMEOUT, LinkKind, RawLink, RawLinkPump, TransportStats, raw_link};

pub const ALPN: &[u8] = b"remoti/1";
const SERVER_NAME: &str = "remoti.peer";
const MAX_RECORD: usize = MAX_MESSAGE_BYTES + RECORD_OVERHEAD;
const STUN_TIMEOUT: Duration = Duration::from_millis(1200);
/// Total budget for reaching STUN servers; gathering sits on the connect path.
/// Configured STUN servers to resolve per family before capping, so an
/// IPv4-heavy list cannot hide an IPv6 server.
const MAX_STUN_SERVERS: usize = 8;

const GATHER_TIMEOUT: Duration = Duration::from_millis(2500);
const PUNCH_INTERVAL: Duration = Duration::from_millis(80);
const PUNCH_DURATION: Duration = Duration::from_secs(4);
/// Gap between dialing one candidate and the next (Happy Eyeballs style).
const DIAL_STAGGER: Duration = Duration::from_millis(250);
/// Pause before re-dialing every candidate that has already failed once.
const DIAL_RETRY: Duration = Duration::from_millis(120);
/// Budget for one candidate's handshake. A peer that is up answers in well
/// under this; one that is not must not hold the whole dial window.
const DIAL_ATTEMPT: Duration = Duration::from_millis(1500);
const STATS_INTERVAL: Duration = Duration::from_millis(250);
const PUNCH_PAYLOAD: &[u8] = b"RMTI";
/// Peer-supplied candidates are unauthenticated until key confirmation, so the
/// list is capped: every entry costs one punch target and one QUIC dial.
pub const MAX_CANDIDATES: usize = 12;
/// Handshakes the host holds open at once while waiting for the session connection.
const MAX_PENDING_ACCEPTS: usize = 8;
/// How long an accepted handshake may take to open its control stream. A peer
/// that completes TLS and then stalls is evicted instead of holding a slot, so
/// idle handshakes can never keep the real viewer out.
const STREAM_OPEN_WAIT: Duration = Duration::from_secs(3);
/// How long the host waits for the viewer's audio stream before running without
/// it. A peer that predates audio never opens one, and that is not an error.
const AUDIO_STREAM_WAIT: Duration = Duration::from_secs(10);
/// First byte the viewer writes on the audio stream. The control stream starts
/// with a zero length marker, so the two are distinguishable without relying on
/// the order the peer happened to open them in.
const AUDIO_STREAM_TAG: u8 = 0xA0;
/// Tag on the first byte of a stream carrying one file transfer. Tagged like
/// audio rather than inferred, because the pump must route it without guessing
/// and a peer that predates files ignores it instead of misreading it as video.
const FILE_STREAM_TAG: u8 = 0xB0;
/// Delay before the viewer opens the audio stream, so it can never race the
/// control stream or key confirmation.
const AUDIO_OPEN_DELAY: Duration = Duration::from_secs(1);

#[derive(Debug, thiserror::Error)]
pub enum NetworkError {
    #[error("io: {0}")]
    Io(#[from] std::io::Error),
    #[error("tls configuration: {0}")]
    Tls(#[from] rustls::Error),
    #[error("certificate generation: {0}")]
    Cert(#[from] rcgen::Error),
    #[error("quic configuration: {0}")]
    QuicConfig(String),
    #[error("quic connect: {0}")]
    Connect(#[from] quinn::ConnectError),
    #[error("quic connection: {0}")]
    Connection(#[from] quinn::ConnectionError),
    /// Every candidate was dialled and each attempt hit its own deadline.
    #[error("direct dial timed out after {attempts} attempts (last: {last})")]
    DialTimeout { attempts: usize, last: String },
    /// The peer answered, but refused or tore down the connection.
    #[error("direct dial refused after {attempts} attempts (last: {last})")]
    DialRefused { attempts: usize, last: String },
    /// There was nothing to dial at all.
    #[error("no dialable candidate")]
    Unreachable,
}

/// Ephemeral, self-signed QUIC identity for one hosting session.
pub struct HostCertificate {
    cert: CertificateDer<'static>,
    key: PrivatePkcs8KeyDer<'static>,
    pub sha256: [u8; 32],
}

impl HostCertificate {
    pub fn generate() -> Result<Self, NetworkError> {
        let certified = rcgen::generate_simple_self_signed(vec![SERVER_NAME.to_owned()])?;
        let cert = certified.cert.der().clone();
        let key = PrivatePkcs8KeyDer::from(certified.key_pair.serialize_der());
        let mut sha256 = [0u8; 32];
        sha256.copy_from_slice(digest(&SHA256, cert.as_ref()).as_ref());
        Ok(Self { cert, key, sha256 })
    }
}

fn provider() -> Arc<CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

fn transport_config() -> Arc<TransportConfig> {
    let mut t = TransportConfig::default();
    t.keep_alive_interval(Some(Duration::from_secs(3)));
    // Short idle timeout so dead paths are detected quickly and the session
    // layer can reconnect or fall back.
    if let Ok(idle) = quinn::IdleTimeout::try_from(Duration::from_secs(10)) {
        t.max_idle_timeout(Some(idle));
    }
    t.max_concurrent_uni_streams(VarInt::from_u32(256));
    t.max_concurrent_bidi_streams(VarInt::from_u32(4));
    // BBR tracks bandwidth/RTT instead of reacting only to loss: better for
    // interactive video on lossy Wi-Fi/cellular links.
    t.congestion_controller_factory(Arc::new(quinn::congestion::BbrConfig::default()));
    t.initial_rtt(Duration::from_millis(80));
    Arc::new(t)
}

/// UDP sockets for gathering, punching and QUIC, one per address family.
///
/// Two real sockets rather than one dual-stack socket: a dual-stack socket
/// presents IPv4 peers as `::ffff:a.b.c.d`, and quinn on such a socket completes
/// the TLS handshake but never delivers 1-RTT data to the server on macOS. A
/// v6-only socket behaves correctly.
pub struct Sockets {
    pub v4: Option<UdpSocket>,
    pub v6: Option<UdpSocket>,
}

impl Sockets {
    fn iter(&self) -> impl Iterator<Item = (Family, &UdpSocket)> {
        [(Family::V4, self.v4.as_ref()), (Family::V6, self.v6.as_ref())]
            .into_iter()
            .filter_map(|(family, socket)| socket.map(|s| (family, s)))
    }

    pub fn families(&self) -> Vec<Family> {
        self.iter().map(|(family, _)| family).collect()
    }
}

/// Binds one socket per available address family, preferring the same port so a
/// peer only has to remember one port number per session.
pub async fn bind_udp(port: u16) -> Result<Sockets, NetworkError> {
    let v4 = UdpSocket::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), port)).await?;
    let v4_port = v4.local_addr().map(|a| a.port()).unwrap_or(port);
    // A failure here only means this host has no usable IPv6.
    let v6 = match bind_v6(v4_port) {
        Ok(socket) => Some(socket),
        Err(e) => {
            debug!(error = %e, "no ipv6 udp socket; running IPv4 only");
            None
        }
    };
    Ok(Sockets { v4: Some(v4), v6 })
}

/// A v6-only socket, so IPv4 traffic stays on the IPv4 socket and never reaches
/// quinn with a mapped source address.
fn bind_v6(port: u16) -> std::io::Result<UdpSocket> {
    let socket = Socket::new(Domain::IPV6, Type::DGRAM, Some(SocketProtocol::UDP))?;
    socket.set_only_v6(true)?;
    socket.bind(&SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port).into())?;
    socket.set_nonblocking(true)?;
    UdpSocket::from_std(socket.into())
}

/// Normalizes an address observed by STUN into the family it really belongs to,
/// so `::ffff:a.b.c.d` is not advertised as IPv6.
fn wire_addr(addr: SocketAddr) -> SocketAddr {
    match addr {
        SocketAddr::V6(a) => {
            a.ip().to_ipv4_mapped().map_or(SocketAddr::V6(a), |ip| SocketAddr::new(IpAddr::V4(ip), a.port()))
        }
        v4 => v4,
    }
}

/// Best local address for `probe`'s family: "connect" a throwaway UDP socket
/// towards a routable address; no packet is sent, the OS picks the interface.
fn primary_local_ip(probe: IpAddr) -> Option<IpAddr> {
    let bind = match probe {
        IpAddr::V4(_) => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
        IpAddr::V6(_) => SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0),
    };
    let s = StdUdpSocket::bind(bind).ok()?;
    s.connect(SocketAddr::new(probe, 9)).ok()?;
    s.local_addr().ok().map(|a| wire_addr(a).ip()).filter(|ip| !ip.is_unspecified())
}

/// Local addresses we can advertise, for the families we bound. The probes are
/// route lookups only and are never sent to.
fn local_ips(families: &[Family]) -> Vec<IpAddr> {
    let mut out = Vec::with_capacity(2);
    for family in families {
        let probe = match family {
            Family::V4 => IpAddr::V4(Ipv4Addr::new(192, 0, 2, 1)),
            Family::V6 => IpAddr::V6(Ipv6Addr::new(0x2001, 0x4860, 0x4860, 0, 0, 0, 0, 0x8888)),
        };
        out.extend(primary_local_ip(probe).filter(|ip| ip.is_ipv4() == (*family == Family::V4)));
    }
    out
}

/// Resolves `host:port` STUN server strings, both address families.
async fn resolve(server: &str) -> Vec<SocketAddr> {
    let target = server.trim_start_matches("stun:");
    match tokio::net::lookup_host(target).await {
        Ok(addrs) => {
            let mut out: Vec<SocketAddr> = Vec::new();
            for addr in addrs {
                if !out.contains(&addr) {
                    out.push(addr);
                }
            }
            out
        }
        Err(e) => {
            debug!(server, error = %e, "stun server did not resolve");
            Vec::new()
        }
    }
}

/// Addresses worth dialing from a peer-supplied candidate list.
///
/// Signaling relays these before either side has proven anything, so an
/// attacker who controls it could otherwise point the victim at thousands of
/// hosts and have it spray UDP probes at them. Unusable addresses are dropped
/// and the list is capped at [`MAX_CANDIDATES`].
pub fn dialable_candidates(list: &[Candidate]) -> Vec<SocketAddr> {
    let mut out: Vec<SocketAddr> = Vec::new();
    for candidate in list {
        if out.len() >= MAX_CANDIDATES {
            break;
        }
        let addr = candidate.addr;
        if addr.port() == 0 || out.contains(&addr) || !plausible(&addr) {
            continue;
        }
        out.push(addr);
    }
    out
}

fn plausible(addr: &SocketAddr) -> bool {
    match wire_addr(*addr).ip() {
        IpAddr::V4(ip) => !(ip.is_unspecified() || ip.is_multicast() || ip.is_broadcast()),
        IpAddr::V6(ip) => !(ip.is_unspecified() || ip.is_multicast()),
    }
}

/// Gathers host + server-reflexive candidates, one set per bound family.
pub async fn gather_candidates(sockets: &Sockets, stun_servers: &[String], rng: &SystemRandom) -> Vec<Candidate> {
    let mut out = Vec::new();
    let locals = local_ips(&sockets.families());
    // Host candidates first, IPv4 before IPv6, so peers dial the family most
    // likely to work first.
    for (family, socket) in sockets.iter() {
        let Ok(local) = socket.local_addr() else {
            warn!(?family, "udp socket has no local address");
            continue;
        };
        for ip in locals.iter().filter(|ip| ip.is_ipv4() == (family == Family::V4)) {
            out.push(Candidate { addr: SocketAddr::new(*ip, local.port()), kind: CandidateKind::Host });
        }
    }

    // One reflexive address per family, found on the socket that family uses so
    // QUIC later reuses the same NAT mapping. Both families run at once: a family
    // whose servers never answer must not spend the whole budget before the other
    // family gets a turn.
    let deadline = Instant::now() + GATHER_TIMEOUT;
    let probes: Vec<_> = sockets
        .iter()
        .map(|(family, socket)| reflexive_candidate(family, socket, stun_servers, deadline, rng))
        .collect();
    for observed in join_all(probes).await.into_iter().flatten() {
        if !out.iter().any(|c| c.addr == observed) {
            out.push(Candidate { addr: observed, kind: CandidateKind::ServerReflexive });
        }
    }
    out.truncate(MAX_CANDIDATES);
    out
}

/// The reflexive address of one family, or `None` when no server of that family
/// answers inside the gather budget.
async fn reflexive_candidate(
    family: Family,
    socket: &UdpSocket,
    stun_servers: &[String],
    deadline: Instant,
    rng: &SystemRandom,
) -> Option<SocketAddr> {
    // Resolve and filter before capping, so IPv6 servers behind IPv4 entries in
    // the configured list still get queried.
    let mut servers = Vec::new();
    for server in stun_servers.iter().take(MAX_STUN_SERVERS) {
        for addr in resolve(server).await {
            if addr.is_ipv4() == (family == Family::V4) && plausible(&addr) && !servers.contains(&addr) {
                servers.push(addr);
            }
        }
        if servers.len() >= 3 {
            break;
        }
    }

    for server_addr in servers.into_iter().take(3) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return None;
        }
        match stun_query(socket, server_addr, left, rng).await {
            Some(mapped) => return Some(wire_addr(mapped)),
            None => debug!(%server_addr, "stun query got no answer"),
        }
    }
    None
}

async fn stun_query(socket: &UdpSocket, server: SocketAddr, wait: Duration, rng: &SystemRandom) -> Option<SocketAddr> {
    let mut txid = [0u8; 12];
    rng.fill(&mut txid).ok()?;
    let req = stun::encode_request(&txid);
    let mut buf = [0u8; 512];
    let attempt = async {
        let mut retransmit = interval(Duration::from_millis(300));
        loop {
            tokio::select! {
                _ = retransmit.tick() => {
                    if let Err(e) = socket.send_to(&req, server).await {
                        debug!(error = %e, "stun send failed");
                        return None;
                    }
                }
                r = socket.recv_from(&mut buf) => {
                    let Ok((n, from)) = r else { return None };
                    if from == server
                        && let Some(addr) = stun::parse_response(&buf[..n], &txid)
                    {
                        return Some(addr);
                    }
                }
            }
        }
    };
    timeout(wait.min(STUN_TIMEOUT), attempt).await.ok().flatten()
}

/// Sends hole-punching probes towards `targets` until cancelled or timed out.
fn spawn_punching(socket: StdUdpSocket, targets: Vec<SocketAddr>, cancel: CancellationToken) {
    tokio::spawn(async move {
        let Ok(socket) = socket.set_nonblocking(true).and_then(|()| UdpSocket::from_std(socket)) else {
            warn!("could not prepare punching socket");
            return;
        };
        let mut tick = interval(PUNCH_INTERVAL);
        let deadline = sleep(PUNCH_DURATION);
        tokio::pin!(deadline);
        loop {
            tokio::select! {
                _ = cancel.cancelled() => return,
                _ = &mut deadline => return,
                _ = tick.tick() => {
                    for t in &targets {
                        if let Err(e) = socket.send_to(PUNCH_PAYLOAD, t).await {
                            debug!(target = %t, error = %e, "punch probe failed");
                        }
                    }
                }
            }
        }
    });
}

fn into_endpoint(
    socket: UdpSocket,
    server: Option<quinn::ServerConfig>,
) -> Result<(Endpoint, StdUdpSocket), NetworkError> {
    let std_socket = socket.into_std()?;
    let punch = std_socket.try_clone()?;
    let endpoint = Endpoint::new(quinn::EndpointConfig::default(), server, std_socket, Arc::new(quinn::TokioRuntime))?;
    Ok((endpoint, punch))
}

/// One incoming handshake and the endpoint it arrived on.
type Arrival = (Family, Endpoint, quinn::Incoming);
/// Re-arming accept loop for a single endpoint.
type Listener<'a> = Pin<Box<dyn Stream<Item = Arrival> + Send + 'a>>;

/// Host side: accepts the viewer's QUIC connection on whichever family it
/// chooses, from one listening socket per family.
pub struct QuicHost {
    endpoints: Vec<(Family, Endpoint)>,
    punch_cancel: CancellationToken,
}

impl QuicHost {
    pub fn new(
        sockets: Sockets,
        cert: &HostCertificate,
        viewer_candidates: &[Candidate],
    ) -> Result<Self, NetworkError> {
        let mut tls = rustls::ServerConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])?
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.clone()], PrivateKeyDer::Pkcs8(cert.key.clone_key()))?;
        tls.alpn_protocols = vec![ALPN.to_vec()];
        tls.max_early_data_size = 0;
        let crypto = QuicServerConfig::try_from(tls).map_err(|e| NetworkError::QuicConfig(e.to_string()))?;
        let mut server = quinn::ServerConfig::with_crypto(Arc::new(crypto));
        server.transport_config(transport_config());
        server.migration(true);

        let supplied = viewer_candidates.len();
        let dialable = dialable_candidates(viewer_candidates);
        if supplied > dialable.len() {
            debug!(supplied, usable = dialable.len(), "filtered peer candidates");
        }

        let punch_cancel = CancellationToken::new();
        let mut endpoints = Vec::with_capacity(2);
        for (family, socket) in [(Family::V4, sockets.v4), (Family::V6, sockets.v6)] {
            let Some(socket) = socket else { continue };
            let (endpoint, punch) = into_endpoint(socket, Some(server.clone()))?;
            // Punch only at addresses this socket can actually reach.
            let targets: Vec<SocketAddr> =
                dialable.iter().copied().filter(|a| a.is_ipv4() == (family == Family::V4)).collect();
            spawn_punching(punch, targets, punch_cancel.clone());
            endpoints.push((family, endpoint));
        }
        if endpoints.is_empty() {
            return Err(NetworkError::Unreachable);
        }
        Ok(Self { endpoints, punch_cancel })
    }

    /// Accepts the viewer's session connection and wraps it as a [`RawLink`].
    /// The caller authenticates it via key confirmation.
    ///
    /// A peer that advertises several candidates can complete a TLS handshake on
    /// more than one connection, on either family, so each handshake races to be
    /// the one that carries the viewer's control stream. Nothing is detached and
    /// the number in flight is bounded, so an unauthenticated peer that
    /// handshakes without ever opening a stream holds a fixed amount of state,
    /// and every losing connection is closed as soon as this returns.
    pub async fn accept(&self, wait: Duration) -> Result<RawLink, NetworkError> {
        let picked = timeout(wait, async {
            let listeners: Vec<Listener<'_>> = self
                .endpoints
                .iter()
                .map(|(family, endpoint)| {
                    let family = *family;
                    let arm = endpoint.clone();
                    stream::unfold(arm, move |endpoint| {
                        let (family, owned) = (family, endpoint.clone());
                        async move {
                            let incoming = endpoint.accept().await?;
                            Some(((family, owned, incoming), endpoint))
                        }
                    })
                })
                .map(|s| Box::pin(s) as Listener<'_>)
                .collect();
            let mut incoming = stream::select_all(listeners);
            let mut racing = FuturesUnordered::new();
            loop {
                if racing.len() >= MAX_PENDING_ACCEPTS {
                    match racing.next().await {
                        Some(Some(hit)) => return Ok(hit),
                        Some(None) => continue,
                        None => return Err(NetworkError::Unreachable),
                    }
                }
                let arrived = if racing.is_empty() {
                    incoming.next().await
                } else {
                    tokio::select! {
                        next = incoming.next() => next,
                        hit = racing.next() => match hit {
                            Some(Some(hit)) => return Ok(hit),
                            Some(None) | None => continue,
                        },
                    }
                };
                let Some((_, endpoint, pending)) = arrived else {
                    return Err(NetworkError::Unreachable);
                };
                racing.push(async move {
                    let conn = pending.await.ok()?;
                    // Only the viewer opens a control stream; anything else is a
                    // candidate that lost the peer's own race.
                    let (control, audio_from_viewer) = accept_viewer_streams(&conn).await?;
                    Some((conn, control, audio_from_viewer, endpoint))
                });
            }
        })
        .await
        .map_err(|_| NetworkError::Unreachable)??;
        let (conn, control, audio_from_viewer, endpoint) = picked;
        info!(remote = %conn.remote_address(), "quic connection accepted");
        self.punch_cancel.cancel();
        // The viewer opens the audio stream when it wants audio; the pump
        // accepts it in the background so the connect path never waits on it.
        let audio = match audio_from_viewer {
            Some(streams) => AudioLink::Ready(streams),
            None => AudioLink::Accept,
        };
        Ok(spawn_pump(conn, control, audio, endpoint))
    }
}

impl Drop for QuicHost {
    fn drop(&mut self) {
        self.punch_cancel.cancel();
    }
}

/// Pins the host certificate by SHA-256; WebPKI names are meaningless for
/// ephemeral peer certificates.
#[derive(Debug)]
struct PinnedCert {
    sha256: [u8; 32],
    provider: Arc<CryptoProvider>,
}

impl ServerCertVerifier for PinnedCert {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let got = digest(&SHA256, end_entity.as_ref());
        // Fingerprints are public; equality is all that matters here.
        if got.as_ref() == self.sha256.as_slice() {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(rustls::CertificateError::ApplicationVerificationFailure))
        }
    }

    fn verify_tls12_signature(
        &self,
        _message: &[u8],
        _cert: &CertificateDer<'_>,
        _dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        // QUIC mandates TLS 1.3.
        Err(rustls::Error::PeerIncompatible(rustls::PeerIncompatible::Tls12NotOffered))
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

/// Viewer side: connects to whichever host candidate answers first, dialing
/// each candidate from the socket of its own family.
pub async fn connect_viewer(
    sockets: Sockets,
    host_candidates: &[Candidate],
    cert_sha256: [u8; 32],
    wait: Duration,
) -> Result<RawLink, NetworkError> {
    let provider = provider();
    let mut tls = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedCert { sha256: cert_sha256, provider }))
        .with_no_client_auth();
    tls.alpn_protocols = vec![ALPN.to_vec()];
    tls.enable_early_data = false;
    let crypto = QuicClientConfig::try_from(tls).map_err(|e| NetworkError::QuicConfig(e.to_string()))?;
    let mut client = quinn::ClientConfig::new(Arc::new(crypto));
    client.transport_config(transport_config());

    let supplied = host_candidates.len();
    let dialable = dialable_candidates(host_candidates);
    if supplied > dialable.len() {
        debug!(supplied, usable = dialable.len(), "filtered peer candidates");
    }

    let punch_cancel = CancellationToken::new();
    let mut endpoints: Vec<(Family, Endpoint)> = Vec::with_capacity(2);
    for (family, socket) in [(Family::V4, sockets.v4), (Family::V6, sockets.v6)] {
        let Some(socket) = socket else { continue };
        let targets: Vec<SocketAddr> =
            dialable.iter().copied().filter(|a| a.is_ipv4() == (family == Family::V4)).collect();
        // Nothing to dial on this family: do not bind it at all.
        if targets.is_empty() {
            continue;
        }
        let (mut endpoint, punch) = into_endpoint(socket, None)?;
        endpoint.set_default_client_config(client.clone());
        spawn_punching(punch, targets, punch_cancel.clone());
        endpoints.push((family, endpoint));
    }
    if endpoints.is_empty() {
        return Err(NetworkError::Unreachable);
    }

    let race = async {
        let deadline = Instant::now() + wait;
        let started = Instant::now();
        let mut attempts_made = 0usize;
        let mut last_error = String::from("no attempt was made");
        let mut last_was_timeout = false;
        loop {
            let mut attempts = FuturesUnordered::new();
            // Happy eyeballs: each candidate is dialed a stagger interval after
            // the previous one, so a peer with several candidates normally gets a
            // single connection instead of one per address.
            for (index, addr) in dialable.iter().copied().enumerate() {
                let family = Family::of(addr);
                let Some((_, endpoint)) = endpoints.iter().find(|(f, _)| *f == family) else {
                    continue;
                };
                let endpoint = endpoint.clone();
                let delay = DIAL_STAGGER * index as u32;
                attempts.push(async move {
                    if !delay.is_zero() {
                        sleep(delay).await;
                    }
                    let at = Instant::now();
                    let result = match endpoint.connect(addr, SERVER_NAME) {
                        Ok(connecting) => match timeout(DIAL_ATTEMPT, connecting).await {
                            Ok(Ok(conn)) => Ok(conn),
                            Ok(Err(e)) => Err((classify(&e), e.to_string())),
                            Err(_) => Err((DialKind::Timeout, format!("no handshake within {DIAL_ATTEMPT:?}"))),
                        },
                        Err(e) => Err((DialKind::Refused, e.to_string())),
                    };
                    (addr, result, endpoint, at.elapsed())
                });
            }
            while let Some((addr, result, endpoint, elapsed)) = attempts.next().await {
                attempts_made += 1;
                match result {
                    Ok(conn) => return Ok((conn, endpoint)),
                    Err((kind, e)) => {
                        debug!(%addr, ?kind, elapsed_ms = elapsed.as_millis(), error = %e, "dial attempt failed");
                        last_was_timeout = kind == DialKind::Timeout;
                        last_error = format!("{addr}: {e}");
                    }
                }
            }
            // Every candidate failed once. The peer may still be bringing its
            // endpoint up, so keep trying until the deadline instead of falling
            // straight through to the relay.
            if Instant::now() + DIAL_RETRY >= deadline {
                warn!(
                    attempts = attempts_made,
                    elapsed_ms = started.elapsed().as_millis(),
                    budget_ms = wait.as_millis(),
                    candidates = dialable.len(),
                    last_error,
                    "direct dial exhausted"
                );
                return Err(if last_was_timeout {
                    NetworkError::DialTimeout { attempts: attempts_made, last: last_error }
                } else {
                    NetworkError::DialRefused { attempts: attempts_made, last: last_error }
                });
            }
            sleep(DIAL_RETRY).await;
        }
    };
    let raced = timeout(wait, race).await.map_err(|_| NetworkError::Unreachable);
    punch_cancel.cancel();
    let (conn, endpoint) = raced??;
    info!(remote = %conn.remote_address(), "quic connection established");
    let (mut send, recv) = conn.open_bi().await?;
    // Streams are only announced once data flows; send a zero-length marker so
    // the host's accept_bi() resolves immediately.
    send.write_all(&0u32.to_le_bytes()).await.map_err(|e| NetworkError::QuicConfig(e.to_string()))?;
    // Audio is a stream this side opens, so a host that predates audio simply
    // ignores it and the session continues without sound.
    // Audio is opened from the pump once the session is up, never on the
    // connect path: a second stream here races the control stream.
    Ok(spawn_pump(conn, (send, recv), AudioLink::Open, endpoint))
}

/// How this side gets the audio stream: opened locally by the viewer, or
/// accepted from the viewer by the host once it arrives.
enum AudioLink {
    Ready((SendStream, RecvStream)),
    /// The viewer opens the stream itself, once the session is established.
    Open,
    /// The host accepts the stream the viewer opened.
    Accept,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DialKind {
    Timeout,
    Refused,
}

/// A handshake that ran out of time is a different failure from one the peer
/// rejected, and the two want different responses.
fn classify(e: &quinn::ConnectionError) -> DialKind {
    match e {
        quinn::ConnectionError::TimedOut | quinn::ConnectionError::Reset => DialKind::Timeout,
        _ => DialKind::Refused,
    }
}

/// Accepts the viewer's streams in whichever order they arrive: the control
/// stream starts with a zero marker, the audio stream with [`AUDIO_STREAM_TAG`].
async fn accept_viewer_streams(
    conn: &Connection,
) -> Option<((SendStream, RecvStream), Option<(SendStream, RecvStream)>)> {
    let mut audio = None;
    for _ in 0..2 {
        let (send, mut recv) = match timeout(STREAM_OPEN_WAIT, conn.accept_bi()).await {
            Ok(Ok(streams)) => streams,
            _ => return None,
        };
        // Bounded: any client can complete the handshake, so a peer that opens a
        // stream and then stalls must not hold this accept slot.
        let mut tag = [0u8; 1];
        if !matches!(timeout(STREAM_OPEN_WAIT, recv.read_exact(&mut tag)).await, Ok(Ok(()))) {
            return None;
        }
        if tag[0] == AUDIO_STREAM_TAG {
            // Tag, then the full four-byte open marker.
            let mut marker = [0u8; 4];
            if !matches!(timeout(STREAM_OPEN_WAIT, recv.read_exact(&mut marker)).await, Ok(Ok(()))) {
                return None;
            }
            audio = Some((send, recv));
            continue;
        }
        if tag[0] == FILE_STREAM_TAG {
            // Files cannot be offered before key confirmation, so a stream here
            // is either a very early offer or a peer probing: drop it and keep
            // looking for the control stream rather than failing the session.
            debug!("file stream offered during connect; ignored");
            continue;
        }
        // The control stream's first byte is already part of its zero marker.
        let mut rest = [0u8; 3];
        if !matches!(timeout(STREAM_OPEN_WAIT, recv.read_exact(&mut rest)).await, Ok(Ok(()))) {
            return None;
        }
        return Some(((send, recv), audio));
    }
    None
}

/// Routes every stream the peer opens after the session is up by its first
/// byte: audio to the audio link, files to the session's file transfers.
/// Anything else was already accepted on the connect path (the control stream)
/// or is garbage, and is dropped.
async fn run_stream_router(
    conn: Connection,
    audio: mpsc::Sender<(SendStream, RecvStream)>,
    files: mpsc::Sender<crate::transport::FileStream>,
) {
    loop {
        let Ok((send, mut recv)) = conn.accept_bi().await else { return };
        let audio = audio.clone();
        let files = files.clone();
        tokio::spawn(async move {
            let mut tag = [0u8; 1];
            // Bounded for the same reason as on the connect path: a peer that
            // opens a stream and stalls must not pin this task.
            if !matches!(timeout(STREAM_OPEN_WAIT, recv.read_exact(&mut tag)).await, Ok(Ok(()))) {
                return;
            }
            let is_audio = match tag[0] {
                AUDIO_STREAM_TAG => true,
                FILE_STREAM_TAG => false,
                other => {
                    debug!(tag = other, "unroutable stream; dropped");
                    return;
                }
            };
            // Both audio and files open with the same four-byte marker, so the
            // record readers behind them start on a record boundary.
            let mut marker = [0u8; 4];
            if !matches!(timeout(STREAM_OPEN_WAIT, recv.read_exact(&mut marker)).await, Ok(Ok(()))) {
                return;
            }
            if is_audio {
                let _ = audio.send((send, recv)).await;
            } else {
                let _ = files.send(crate::transport::quic_file_stream(send, recv)).await;
            }
        });
    }
}

/// Answers the session's requests for a fresh file stream. Requests arrive from
/// a task that is already holding the file open, so a refusal here is reported
/// to the user rather than retried.
async fn run_file_opener(conn: Connection, mut requests: mpsc::Receiver<crate::transport::FileOpenRequest>) {
    while let Some(reply) = requests.recv().await {
        let streams = match timeout(STREAM_OPEN_WAIT, conn.open_bi()).await {
            Ok(Ok((mut send, recv))) => {
                let tagged = send.write_all(&[FILE_STREAM_TAG]).await.is_ok()
                    && send.write_all(&0u32.to_le_bytes()).await.is_ok();
                if tagged { Some((send, recv)) } else { None }
            }
            Ok(Err(e)) => {
                debug!(error = %e, "could not open a file stream");
                None
            }
            Err(_) => {
                debug!("file stream open timed out");
                None
            }
        };
        // The requester may have given up (session ended, user cancelled).
        let _ = reply.send(streams.map(|(send, recv)| crate::transport::quic_file_stream(send, recv)));
    }
}

/// Carries audio records once the stream exists. On the host the stream comes
/// from the viewer, so it is accepted here in the background: the connect path
/// must never wait on audio, and a peer without audio simply times out.
async fn run_audio_io(
    link: AudioLink,
    conn: Connection,
    mut accepted: mpsc::Receiver<(SendStream, RecvStream)>,
    mut audio_rx: mpsc::Receiver<Vec<u8>>,
    inbound_tx: mpsc::Sender<(Channel, Vec<u8>)>,
) {
    let (mut send, mut recv) = match link {
        AudioLink::Ready(streams) => streams,
        AudioLink::Open => {
            // Let the control stream and key confirmation finish first.
            sleep(AUDIO_OPEN_DELAY).await;
            match conn.open_bi().await {
                Ok((mut send, recv)) => {
                    let _ = send.write_all(&[AUDIO_STREAM_TAG]).await;
                    let _ = send.write_all(&0u32.to_le_bytes()).await;
                    (send, recv)
                }
                Err(e) => {
                    debug!(error = %e, "could not open the audio stream");
                    return;
                }
            }
        }
        // The stream arrived from the router, which already read its tag.
        AudioLink::Accept => match timeout(AUDIO_STREAM_WAIT, accepted.recv()).await {
            Ok(Some(streams)) => streams,
            _ => return,
        },
    };

    let writer = async {
        while let Some(rec) = audio_rx.recv().await {
            let len = rec.len() as u32;
            if send.write_all(&len.to_le_bytes()).await.is_err() || send.write_all(&rec).await.is_err() {
                return;
            }
        }
    };
    let reader = async {
        let mut len_buf = [0u8; 4];
        loop {
            if recv.read_exact(&mut len_buf).await.is_err() {
                return;
            }
            let len = u32::from_le_bytes(len_buf) as usize;
            if len == 0 {
                continue; // stream-open marker
            }
            if len > MAX_RECORD {
                warn!(len, "oversized audio record; closing");
                return;
            }
            let mut rec = vec![0u8; len];
            if recv.read_exact(&mut rec).await.is_err() {
                return;
            }
            if inbound_tx.try_send((Channel::Audio, rec)).is_err() {
                debug!("inbound audio queue full; frame dropped");
            }
        }
    };
    tokio::select! {
        _ = writer => {}
        _ = reader => {}
    }
}

fn spawn_pump(conn: Connection, control: (SendStream, RecvStream), audio: AudioLink, endpoint: Endpoint) -> RawLink {
    let cancel = CancellationToken::new();
    let (link, pump) = raw_link(LinkKind::Quic, cancel);
    tokio::spawn(run_pump(conn, control, audio, pump, endpoint));
    link
}

async fn run_pump(
    conn: Connection,
    control: (SendStream, RecvStream),
    audio: AudioLink,
    pump: RawLinkPump,
    endpoint: Endpoint,
) {
    let RawLinkPump {
        mut control_rx,
        mut video_rx,
        audio_rx,
        // QUIC carries files on their own streams, so this queue stays empty.
        file_rec_rx: _,
        file_open_rx,
        file_in_tx,
        inbound_tx,
        stats_tx,
        cancel,
        done,
    } = pump;
    let (mut ctrl_send, mut ctrl_recv) = control;
    // One accept loop owns every stream the peer opens after the session is up,
    // so a file stream can never be answered by whoever happens to be waiting
    // for audio.
    let (audio_accept_tx, audio_accept_rx) = mpsc::channel::<(SendStream, RecvStream)>(1);
    tokio::spawn(run_stream_router(conn.clone(), audio_accept_tx, file_in_tx));
    tokio::spawn(run_audio_io(audio, conn.clone(), audio_accept_rx, audio_rx, inbound_tx.clone()));
    let file_opener = run_file_opener(conn.clone(), file_open_rx);
    let backlog = Arc::new(AtomicUsize::new(0));
    // Control outranks video when the congestion window is tight.
    if let Err(e) = ctrl_send.set_priority(10) {
        debug!(error = %e, "could not prioritize control stream");
    }

    let writer = async {
        loop {
            tokio::select! {
                rec = control_rx.recv() => {
                    let Some(rec) = rec else { return };
                    let len = rec.len() as u32;
                    if ctrl_send.write_all(&len.to_le_bytes()).await.is_err() || ctrl_send.write_all(&rec).await.is_err() {
                        return;
                    }
                }
                rec = video_rx.recv() => {
                    let Some(rec) = rec else { return };
                    let conn = conn.clone();
                    let backlog = backlog.clone();
                    backlog.fetch_add(1, Ordering::Relaxed);
                    tokio::spawn(async move {
                        let result = async {
                            let mut s = conn.open_uni().await.map_err(|e| e.to_string())?;
                            s.write_all(&rec).await.map_err(|e| e.to_string())?;
                            s.finish().map_err(|e| e.to_string())
                        }.await;
                        if let Err(e) = result {
                            debug!(error = %e, "video stream write failed");
                        }
                        backlog.fetch_sub(1, Ordering::Relaxed);
                    });
                }
            }
        }
    };

    let control_reader = async {
        let mut len_buf = [0u8; 4];
        loop {
            if ctrl_recv.read_exact(&mut len_buf).await.is_err() {
                return;
            }
            let len = u32::from_le_bytes(len_buf) as usize;
            if len == 0 {
                continue; // stream-open marker
            }
            if len > MAX_RECORD {
                warn!(len, "oversized control record; closing");
                return;
            }
            let mut rec = vec![0u8; len];
            if ctrl_recv.read_exact(&mut rec).await.is_err() {
                return;
            }
            if inbound_tx.send((Channel::Control, rec)).await.is_err() {
                return;
            }
        }
    };

    let video_reader = async {
        loop {
            let Ok(mut stream) = conn.accept_uni().await else { return };
            let tx = inbound_tx.clone();
            tokio::spawn(async move {
                match stream.read_to_end(MAX_RECORD).await {
                    Ok(rec) => {
                        // Never block the reader on a slow consumer: drop instead.
                        if tx.try_send((Channel::Video, rec)).is_err() {
                            debug!("inbound video queue full; frame dropped");
                        }
                    }
                    Err(e) => debug!(error = %e, "video stream read failed"),
                }
            });
        }
    };

    let stats = async {
        let mut tick = interval(STATS_INTERVAL);
        let (mut last_sent, mut last_lost) = (0u64, 0u64);
        loop {
            tick.tick().await;
            let s = conn.stats();
            let sent = s.path.sent_packets.saturating_sub(last_sent);
            let lost = s.path.lost_packets.saturating_sub(last_lost);
            last_sent = s.path.sent_packets;
            last_lost = s.path.lost_packets;
            let loss = if sent == 0 { 0.0 } else { (lost as f32 / sent as f32).min(1.0) };
            let snapshot = TransportStats {
                rtt: s.path.rtt,
                loss,
                cwnd: Some(s.path.cwnd),
                video_backlog: backlog.load(Ordering::Relaxed),
            };
            if stats_tx.send(snapshot).is_err() {
                return;
            }
        }
    };

    tokio::select! {
        _ = cancel.cancelled() => {}
        _ = writer => {}
        _ = control_reader => {}
        _ = video_reader => {}
        _ = stats => {}
        _ = file_opener => {}
        reason = conn.closed() => info!(%reason, "quic connection closed"),
    }
    // Flush control records queued before the close (Bye, input releases)
    // and wait for the peer to acknowledge them before closing the connection.
    let flush = async {
        while let Ok(rec) = control_rx.try_recv() {
            let len = rec.len() as u32;
            if ctrl_send.write_all(&len.to_le_bytes()).await.is_err() || ctrl_send.write_all(&rec).await.is_err() {
                return;
            }
        }
        if ctrl_send.finish().is_ok() {
            let _ = ctrl_send.stopped().await;
        }
    };
    let _ = timeout(FLUSH_TIMEOUT, flush).await;
    conn.close(VarInt::from_u32(0), b"bye");
    cancel.cancel();
    // Give the CONNECTION_CLOSE frame a moment to leave before the socket drops.
    let _ = timeout(Duration::from_millis(200), endpoint.wait_idle()).await;
    done.cancel();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(ip: &str, port: u16) -> Candidate {
        Candidate { addr: format!("{ip}:{port}").parse().unwrap(), kind: CandidateKind::Host }
    }

    #[test]
    fn wire_addresses_stay_in_their_native_family() {
        let observed: SocketAddr = "[::ffff:198.51.100.4]:5000".parse().unwrap();
        assert_eq!(wire_addr(observed), "198.51.100.4:5000".parse().unwrap());
        let native: SocketAddr = "[2001:db8::4]:5000".parse().unwrap();
        assert_eq!(wire_addr(native), native);
    }

    #[test]
    fn drops_unusable_candidates() {
        let list = vec![
            candidate("0.0.0.0", 4433),
            candidate("203.0.113.9", 0),
            candidate("224.0.0.1", 4433),
            candidate("255.255.255.255", 4433),
            candidate("[::]", 4433),
            candidate("[ff02::1]", 4433),
            candidate("198.51.100.4", 4433),
            candidate("198.51.100.4", 4433),
        ];
        assert_eq!(dialable_candidates(&list), vec!["198.51.100.4:4433".parse::<SocketAddr>().unwrap()]);
    }

    #[test]
    fn caps_peer_supplied_candidates() {
        // Signaling is unauthenticated at this point: an attacker filling the
        // 64 KiB offer with addresses must not become thousands of punch targets.
        let list: Vec<Candidate> = (1..=4000u16)
            .map(|i| candidate(&format!("198.{}.{}.{}", 51 + i / 256, i % 256, (i % 200) + 1), 4000 + i))
            .collect();
        assert_eq!(dialable_candidates(&list).len(), MAX_CANDIDATES);
    }

    #[test]
    fn keeps_both_families() {
        let list = vec![candidate("198.51.100.4", 4433), candidate("[2001:db8::4]", 4433)];
        assert_eq!(dialable_candidates(&list).len(), 2);
    }

    /// A peer that completes the handshake and never opens a stream must not be
    /// able to hold the accept slots and keep the real viewer out.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn idle_handshakes_do_not_block_the_viewer() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let host_sockets = bind_udp(0).await.unwrap();
        let port = host_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
        let cert = HostCertificate::generate().unwrap();
        let host = QuicHost::new(host_sockets, &cert, &[]).unwrap();
        let host_addr: SocketAddr = format!("127.0.0.1:{port}").parse().unwrap();

        let accept = tokio::spawn(async move { host.accept(Duration::from_secs(20)).await });
        // Let the accept loop start draining handshakes before they arrive.
        sleep(Duration::from_millis(100)).await;

        // Fill and overrun every accept slot with connections that never open a
        // stream, which is what a peer racing candidates looks like.
        let mut idle = Vec::new();
        for _ in 0..(MAX_PENDING_ACCEPTS + 2) {
            let provider = provider();
            let mut tls = rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_protocol_versions(&[&rustls::version::TLS13])
                .unwrap()
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(PinnedCert { sha256: cert.sha256, provider }))
                .with_no_client_auth();
            tls.alpn_protocols = vec![ALPN.to_vec()];
            let mut client = quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls).unwrap()));
            client.transport_config(transport_config());
            let mut endpoint = Endpoint::client("127.0.0.1:0".parse().unwrap()).unwrap();
            endpoint.set_default_client_config(client);
            idle.push(endpoint.connect(host_addr, SERVER_NAME).unwrap().await.unwrap());
        }

        let targets = [Candidate { addr: host_addr, kind: CandidateKind::Host }];
        let link = timeout(
            Duration::from_secs(20),
            connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, Duration::from_secs(20)),
        )
        .await
        .expect("viewer was locked out by idle handshakes")
        .expect("viewer connect failed");
        let mut host_link = accept.await.unwrap().expect("host never accepted the viewer");

        link.control_tx.send(vec![4, 2]).await.unwrap();
        let (_, payload) = timeout(Duration::from_secs(5), host_link.inbound_rx.recv()).await.unwrap().unwrap();
        assert_eq!(payload, vec![4, 2]);
        drop(idle);
    }

    /// A direct path that cannot work must spend its phase, not the session
    /// window: the relay is offered as soon as this returns.
    #[tokio::test]
    async fn a_dead_direct_path_returns_within_its_phase() {
        let blackhole = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = blackhole.local_addr().unwrap();
        let targets = [Candidate { addr, kind: CandidateKind::Host }];
        let cert = HostCertificate::generate().unwrap();

        let started = Instant::now();
        let phase = Duration::from_secs(3);
        let result = connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, phase).await;
        let elapsed = started.elapsed();

        assert!(result.is_err(), "a silent peer cannot connect");
        assert!(elapsed < phase + Duration::from_millis(400), "must give up at its phase boundary, took {elapsed:?}");
    }

    /// Stress harness: a blackholed candidate in front of the real one must not
    /// eat the dial budget. Ignored by default; run with
    /// `cargo test -p remoti-core --lib stress_dial -- --ignored --nocapture`.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore = "stress harness; run explicitly"]
    async fn stress_dial_survives_a_blackholed_candidate() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let rounds: usize = std::env::var("STRESS_ROUNDS").ok().and_then(|v| v.parse().ok()).unwrap_or(20);
        let mut failures = 0usize;
        let mut worst = Duration::ZERO;
        for round in 0..rounds {
            let host_sockets = bind_udp(0).await.unwrap();
            let host_port = host_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
            let cert = HostCertificate::generate().unwrap();
            let host = QuicHost::new(host_sockets, &cert, &[]).unwrap();
            let accept = tokio::spawn(async move { host.accept(Duration::from_secs(8)).await });

            // A bound socket that never answers: packets vanish with no ICMP.
            let blackhole = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let decoy = blackhole.local_addr().unwrap();

            let targets = [
                Candidate { addr: decoy, kind: CandidateKind::Host },
                Candidate {
                    addr: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), host_port),
                    kind: CandidateKind::Host,
                },
            ];
            let started = Instant::now();
            let linked = timeout(
                Duration::from_secs(8),
                connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, Duration::from_secs(8)),
            )
            .await;
            let ok = matches!(linked, Ok(Ok(_)));
            if !ok {
                failures += 1;
            }
            worst = worst.max(started.elapsed());
            let _ = accept.await;
            drop(blackhole);
            println!("stress round {round}: ok={ok} elapsed={:?}", started.elapsed());
        }
        println!("stress: {failures} failures of {rounds}, worst {:?}", worst);
        assert_eq!(failures, 0, "{failures} of {rounds} dials failed with a blackholed candidate present");
    }

    /// The real shape: the host punches at the viewer's advertised candidates
    /// while the viewer dials. Every other test passes an empty list here, so
    /// this is the only one that exercises punching on both sides. Loopback, so
    /// it does not depend on the host's LAN stack carrying UDP to itself.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quic_connects_while_both_sides_punch() {
        let _ = rustls::crypto::ring::default_provider().install_default();

        let host_sockets = bind_udp(0).await.unwrap();
        let host_v4 = host_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
        let viewer_sockets = bind_udp(0).await.unwrap();
        let viewer_v4 = viewer_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();

        let localhost = IpAddr::V4(Ipv4Addr::LOCALHOST);
        let viewer_candidates =
            vec![Candidate { addr: SocketAddr::new(localhost, viewer_v4), kind: CandidateKind::Host }];

        let cert = HostCertificate::generate().unwrap();
        let host = QuicHost::new(host_sockets, &cert, &viewer_candidates).unwrap();
        let host_candidates = [Candidate { addr: SocketAddr::new(localhost, host_v4), kind: CandidateKind::Host }];

        let accept = tokio::spawn(async move { host.accept(Duration::from_secs(8)).await });
        let link = timeout(
            Duration::from_secs(8),
            connect_viewer(viewer_sockets, &host_candidates, cert.sha256, Duration::from_secs(8)),
        )
        .await
        .expect("punching connect timed out")
        .expect("punching connect failed");
        let mut host_link = accept.await.unwrap().expect("punching accept failed");

        link.control_tx.send(vec![3, 1]).await.unwrap();
        let (_, payload) = timeout(Duration::from_secs(5), host_link.inbound_rx.recv()).await.unwrap().unwrap();
        assert_eq!(payload, vec![3, 1]);
    }

    /// The second socket carries the connection when the peer is reachable over
    /// IPv6, which is the whole point of binding both families.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quic_connects_over_ipv6_loopback() {
        let _ = rustls::crypto::ring::default_provider().install_default();

        let host_sockets = bind_udp(0).await.unwrap();
        let Some(v6) = host_sockets.v6.as_ref() else { return };
        let v6_port = v6.local_addr().unwrap().port();

        let cert = HostCertificate::generate().unwrap();
        let host = QuicHost::new(host_sockets, &cert, &[]).unwrap();
        let accept = tokio::spawn(async move { host.accept(Duration::from_secs(8)).await });

        let targets =
            [Candidate { addr: SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), v6_port), kind: CandidateKind::Host }];
        let link = timeout(
            Duration::from_secs(8),
            connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, Duration::from_secs(8)),
        )
        .await
        .expect("ipv6 connect timed out")
        .expect("ipv6 connect failed");
        let mut host_link = accept.await.unwrap().expect("host never accepted the ipv6 viewer");

        link.control_tx.send(vec![6, 1]).await.unwrap();
        let (_, payload) = timeout(Duration::from_secs(5), host_link.inbound_rx.recv()).await.unwrap().unwrap();
        assert_eq!(payload, vec![6, 1]);
    }

    /// A reachable STUN responder is queried even when the host has no default
    /// route to probe for a LAN address (isolated network segments).
    #[tokio::test]
    async fn queries_a_reachable_stun_server() {
        let responder = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let responder_addr = responder.local_addr().unwrap();
        tokio::spawn(async move {
            let mut buf = [0u8; 512];
            while let Ok((n, from)) = responder.recv_from(&mut buf).await {
                if let Some(txid) = stun::parse_request(&buf[..n]) {
                    // Report the peer's own address, as a STUN server would.
                    let reply = stun::encode_response(&txid, from);
                    let _ = responder.send_to(&reply, from).await;
                }
            }
        });

        let socket = bind_udp(0).await.unwrap();
        let gathered = gather_candidates(&socket, &[responder_addr.to_string()], &SystemRandom::new()).await;
        assert!(
            gathered.iter().any(|c| c.kind == CandidateKind::ServerReflexive),
            "a reachable STUN server must be queried: {gathered:?}"
        );
    }

    /// Three IPv4 servers that never answer must not consume the whole gather
    /// budget before the IPv6 pass is even reached.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn slow_ipv4_stun_does_not_starve_ipv6() {
        let sockets = bind_udp(0).await.unwrap();
        if sockets.v6.is_none() {
            return;
        }

        let mut holes = Vec::new();
        let mut servers = Vec::new();
        for _ in 0..3 {
            let hole = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            servers.push(hole.local_addr().unwrap().to_string());
            holes.push(hole);
        }

        let responder = UdpSocket::bind("[::1]:0").await.unwrap();
        let responder_addr = responder.local_addr().unwrap();
        servers.push(responder_addr.to_string());
        tokio::spawn(async move {
            let mut buf = [0u8; 512];
            while let Ok((n, from)) = responder.recv_from(&mut buf).await {
                if let Some(txid) = stun::parse_request(&buf[..n]) {
                    let reply = stun::encode_response(&txid, from);
                    let _ = responder.send_to(&reply, from).await;
                }
            }
        });

        let started = Instant::now();
        let gathered = gather_candidates(&sockets, &servers, &SystemRandom::new()).await;
        assert!(
            gathered.iter().any(|c| c.kind == CandidateKind::ServerReflexive && c.addr.is_ipv6()),
            "an ipv6 reflexive candidate must survive silent ipv4 servers: {gathered:?} in {:?}",
            started.elapsed()
        );
        // Gathering may wait out the silent IPv4 servers, but never past the cap.
        assert!(
            started.elapsed() < GATHER_TIMEOUT + Duration::from_millis(500),
            "gathering overran its budget: {:?}",
            started.elapsed()
        );
        drop(holes);
    }

    #[tokio::test]
    async fn gathers_a_local_candidate() {
        let sockets = bind_udp(0).await.unwrap();
        let port = sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
        let gathered = gather_candidates(&sockets, &[], &SystemRandom::new()).await;
        assert!(!gathered.is_empty(), "at least the interface address must be advertised");
        for c in &gathered {
            assert_eq!(c.addr.port(), port, "candidates must reuse the bound port");
            assert_eq!(c.kind, CandidateKind::Host);
        }
    }

    /// The host may see several incoming connections from one viewer (a stale
    /// dial, a punched path); only the one carrying the control stream is the
    /// session.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn quic_connects_with_several_candidates() {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let host_sockets = bind_udp(0).await.unwrap();
        let port = host_sockets.v4.as_ref().unwrap().local_addr().unwrap().port();
        let cert = HostCertificate::generate().unwrap();
        let host = QuicHost::new(host_sockets, &cert, &[]).unwrap();

        let targets = [
            // Nothing listens here: the dials before the real candidate must
            // not stop the session from coming up.
            Candidate { addr: "127.0.0.1:1".parse().unwrap(), kind: CandidateKind::Host },
            Candidate { addr: format!("127.0.0.1:{port}").parse().unwrap(), kind: CandidateKind::Host },
        ];
        let accept = tokio::spawn(async move { host.accept(Duration::from_secs(8)).await });
        let link = timeout(
            Duration::from_secs(8),
            connect_viewer(bind_udp(0).await.unwrap(), &targets, cert.sha256, Duration::from_secs(8)),
        )
        .await
        .expect("multi-candidate connect timed out")
        .expect("multi-candidate connect failed");
        let mut host_link = accept.await.unwrap().expect("host accepted nothing");

        link.control_tx.send(vec![9, 8, 7]).await.unwrap();
        let (channel, payload) = timeout(Duration::from_secs(5), host_link.inbound_rx.recv()).await.unwrap().unwrap();
        assert_eq!(channel, Channel::Control);
        assert_eq!(payload, vec![9, 8, 7]);
        assert_eq!(host_link.kind, LinkKind::Quic);
    }
}
