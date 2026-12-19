//! Health probe used by the container `HEALTHCHECK`.
//!
//! Opening a TCP socket only proves that *something* holds the port. This
//! probe asks the service for `/healthz` and then performs a real WebSocket
//! upgrade on `/ws`, so a router that lost its upgrade route, a hung runtime
//! or a half-started process fails the check instead of passing it.

use std::time::Duration;

use anyhow::{Context, bail};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::time::timeout;

const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
/// Any valid client key works; the server only echoes its SHA-1 digest.
const WS_KEY: &str = "dGhlIHNhbXBsZSBub25jZQ==";
const MAX_HEAD: usize = 8 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
struct Target {
    host: String,
    port: u16,
}

impl Target {
    /// Accepts `127.0.0.1:8080`, `http://127.0.0.1:8080` and `[::1]:8080`.
    fn parse(base: &str) -> anyhow::Result<Self> {
        let trimmed = base.trim();
        let authority = trimmed.strip_prefix("http://").unwrap_or(trimmed).trim_end_matches('/');
        if authority.starts_with("https://") {
            bail!("{base}: the probe speaks plain HTTP internally; the TLS edge is tested by the smoke test");
        }
        if authority.is_empty() || authority.contains('/') {
            bail!("{base}: expected host[:port] or http://host[:port]");
        }
        let (host, port) = if let Some(rest) = authority.strip_prefix('[') {
            let (host, tail) = rest.split_once(']').with_context(|| format!("{base}: unterminated [ipv6]"))?;
            match tail.strip_prefix(':') {
                Some(port) => (format!("[{host}]"), port),
                None if tail.is_empty() => (format!("[{host}]"), ""),
                None => bail!("{base}: expected [ipv6]:port"),
            }
        } else {
            match authority.rsplit_once(':') {
                Some((host, port)) if !host.is_empty() => (host.to_string(), port),
                _ => (authority.to_string(), ""),
            }
        };
        let port = if port.is_empty() { 80 } else { port.parse().with_context(|| format!("{base}: bad port"))? };
        Ok(Self { host, port })
    }

    async fn request(&self, head: String) -> anyhow::Result<String> {
        let connect = format!("{}:{}", self.host, self.port);
        let mut stream = timeout(PROBE_TIMEOUT, TcpStream::connect(&connect))
            .await
            .with_context(|| format!("{connect}: connect timed out"))?
            .with_context(|| format!("{connect}: cannot connect"))?;
        stream.write_all(head.as_bytes()).await.context("write request")?;
        stream.flush().await.context("flush request")?;

        let mut raw = Vec::with_capacity(MAX_HEAD);
        let mut buf = [0u8; 1024];
        loop {
            let n = timeout(PROBE_TIMEOUT, stream.read(&mut buf))
                .await
                .context("read response timed out")?
                .context("read response")?;
            if n == 0 {
                break;
            }
            raw.extend_from_slice(&buf[..n]);
            if raw.windows(4).any(|w| w == b"\r\n\r\n") || raw.len() >= MAX_HEAD {
                break;
            }
        }
        if raw.is_empty() {
            bail!("{connect}: closed the connection without a response");
        }
        Ok(String::from_utf8_lossy(&raw).into_owned())
    }
}

fn status_code(response: &str) -> Option<u16> {
    let line = response.lines().next()?;
    let mut parts = line.split_whitespace();
    let version = parts.next()?;
    if !version.starts_with("HTTP/") {
        return None;
    }
    parts.next()?.parse().ok()
}

/// Probes a running instance: `GET /healthz` must answer `200 ok`, and
/// `GET /ws` must complete a WebSocket upgrade (`101`).
pub async fn probe(base: &str) -> anyhow::Result<()> {
    let target = Target::parse(base)?;
    let host = format!("{}:{}", target.host, target.port);

    let liveness =
        target.request(format!("GET /healthz HTTP/1.1\r\nhost: {host}\r\nconnection: close\r\n\r\n")).await?;
    match status_code(&liveness) {
        Some(200) if liveness.contains("ok") => {}
        Some(code) => bail!("{base}: /healthz answered {code}, expected 200"),
        None => bail!("{base}: /healthz did not answer HTTP"),
    }

    let upgrade = target
        .request(format!(
            "GET /ws HTTP/1.1\r\nhost: {host}\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\
             sec-websocket-key: {WS_KEY}\r\nsec-websocket-version: 13\r\n\r\n"
        ))
        .await?;
    match status_code(&upgrade) {
        Some(101) => Ok(()),
        Some(code) => bail!("{base}: /ws refused the WebSocket upgrade with {code}, expected 101"),
        None => bail!("{base}: /ws did not answer HTTP"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use std::net::SocketAddr;

    use crate::app;
    use crate::state::{AppState, Config};

    fn state() -> std::sync::Arc<AppState> {
        AppState::new(Config {
            relay_url: "ws://127.0.0.1/relay".into(),
            stun: Vec::new(),
            relay_pair_timeout: Duration::from_secs(10),
            relay_idle_timeout: Duration::from_secs(10),
            relay_max_lifetime: Duration::from_secs(60),
        })
    }

    #[test]
    fn parses_loopback_forms() {
        for input in ["127.0.0.1:8080", "http://127.0.0.1:8080", "http://127.0.0.1:8080/"] {
            assert_eq!(Target::parse(input).unwrap(), Target { host: "127.0.0.1".into(), port: 8080 }, "{input}");
        }
        assert_eq!(Target::parse("[::1]:9000").unwrap(), Target { host: "[::1]".into(), port: 9000 });
        assert!(Target::parse("https://signal.example.com").is_err());
        assert!(Target::parse("http://host/path").is_err());
    }

    #[tokio::test]
    async fn probe_passes_against_the_service() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr: SocketAddr = listener.local_addr().expect("addr");
        tokio::spawn(async move {
            let _ = axum::serve(listener, app(state())).await;
        });
        probe(&format!("http://{addr}")).await.expect("probe");
    }

    #[tokio::test]
    async fn probe_fails_when_nothing_answers_a_websocket_upgrade() {
        // An HTTP server without the upgrade route: /healthz alone is not enough.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr: SocketAddr = listener.local_addr().expect("addr");
        tokio::spawn(async move {
            let router = axum::Router::new().route("/healthz", axum::routing::get(|| async { "ok" }));
            let _ = axum::serve(listener, router).await;
        });
        let err = probe(&format!("http://{addr}")).await.expect_err("must fail");
        assert!(err.to_string().contains("404"), "{err}");
    }
}
