//! Half-open pressure: opens N QUIC handshakes to a host's UDP port and holds
//! them, without ever opening a stream or proving a password.
//!
//! This is the cheapest attack there is — one datagram of TLS per connection —
//! so it is the one whose cost the host must cap. An attacker does not verify
//! certificates, and neither does this client.
//!
//! ```text
//! cargo run -p remoti-core --example halfopen_client -- --addr 127.0.0.1:4444 --count 64 --seconds 10
//! ```

use std::sync::Arc;
use std::time::Duration;

use quinn::crypto::rustls::QuicClientConfig;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};

#[derive(Debug)]
struct AcceptAnyCert(Arc<rustls::crypto::CryptoProvider>);

impl ServerCertVerifier for AcceptAnyCert {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(
        &self,
        _m: &[u8],
        _c: &CertificateDer<'_>,
        _d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::PeerIncompatible(rustls::PeerIncompatible::Tls12NotOffered))
    }
    fn verify_tls13_signature(
        &self,
        m: &[u8],
        c: &CertificateDer<'_>,
        d: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(m, c, d, &self.0.signature_verification_algorithms)
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut addr = String::from("127.0.0.1:4444");
    let mut count = 64usize;
    let mut seconds = 10u64;
    let mut iter = args.iter();
    while let Some(flag) = iter.next() {
        match flag.as_str() {
            "--addr" => addr = iter.next().cloned().unwrap_or_default(),
            "--count" => count = iter.next().and_then(|v| v.parse().ok()).unwrap_or(64),
            "--seconds" => seconds = iter.next().and_then(|v| v.parse().ok()).unwrap_or(10),
            other => anyhow::bail!("unknown argument {other}"),
        }
    }
    let addr: std::net::SocketAddr = addr.parse()?;

    let provider = rustls::crypto::ring::default_provider().into();
    let mut tls = rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AcceptAnyCert(provider)))
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"remoti/1".to_vec()];
    let crypto = QuicClientConfig::try_from(tls)?;
    let mut client = quinn::ClientConfig::new(Arc::new(crypto));
    let mut transport = quinn::TransportConfig::default();
    transport.keep_alive_interval(Some(Duration::from_secs(5)));
    client.transport_config(Arc::new(transport));

    let mut endpoint = quinn::Endpoint::client("0.0.0.0:0".parse()?)?;
    endpoint.set_default_client_config(client);

    let mut held = Vec::new();
    let mut failed = 0usize;
    for _ in 0..count {
        match endpoint.connect(addr, "remoti") {
            Ok(connecting) => match tokio::time::timeout(Duration::from_secs(5), connecting).await {
                Ok(Ok(conn)) => held.push(conn),
                _ => failed += 1,
            },
            Err(_) => failed += 1,
        }
    }
    println!("held {} half-open connections ({} failed) for {seconds}s", held.len(), failed);
    tokio::time::sleep(Duration::from_secs(seconds)).await;
    println!("closing {} connections", held.len());
    for conn in held {
        conn.close(quinn::VarInt::from_u32(0), b"done");
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    Ok(())
}
