//! Hostile client: hammers a live host with handshake offers using a wrong
//! password, and reports how many the host actually served.
//!
//! It is the measurement behind the pre-authentication budget: the host should
//! stop doing key exchanges for one source after a handful, and say so.
//!
//! ```text
//! cargo run -p remoti-core --example guess_client -- \
//!     --signaling ws://127.0.0.1:8099/ws --host 123456789 --seconds 30
//! ```
//!
//! It never completes a session on purpose: the cost being measured is the key
//! exchange, which the host performs as soon as it decodes an offer.

use std::sync::Arc;
use std::time::{Duration, Instant};

use remoti_core::handshake::ViewerHandshake;
use remoti_core::identity::DeviceIdentity;
use remoti_core::signaling::{SignalingClient, SignalingEvent};
use remoti_proto::encode_binary;
use remoti_proto::peer::{Capabilities, PeerSignal, VideoCodec};
use remoti_proto::signaling::{ClientMessage, DeviceId, SessionId};
use ring::rand::SystemRandom;
use tokio_util::sync::CancellationToken;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();

    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut signaling_url = String::from("ws://127.0.0.1:8099/ws");
    let mut host_id = String::new();
    let mut seconds = 20u64;
    let mut pause_ms = 0u64;
    let mut iter = args.iter();
    while let Some(flag) = iter.next() {
        match flag.as_str() {
            "--signaling" => signaling_url = iter.next().cloned().unwrap_or_default(),
            "--host" => host_id = iter.next().cloned().unwrap_or_default(),
            "--seconds" => seconds = iter.next().and_then(|v| v.parse().ok()).unwrap_or(20),
            "--pause-ms" => pause_ms = iter.next().and_then(|v| v.parse().ok()).unwrap_or(0),
            other => anyhow::bail!("unknown argument {other}"),
        }
    }
    if host_id.is_empty() {
        anyhow::bail!("--host <device id> is required");
    }
    let host = DeviceId::try_from(host_id).map_err(|e| anyhow::anyhow!(e))?;

    let rng = SystemRandom::new();
    let identity = Arc::new(DeviceIdentity::ephemeral(&rng)?);
    let me = identity.device_id().clone();
    let cancel = CancellationToken::new();
    let SignalingClient { sender, mut events } = SignalingClient::spawn(signaling_url, identity, cancel.clone());

    // Wait to be on the wire before guessing; a rejected socket is not a result.
    let connected = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(ev) = events.recv().await {
            if matches!(ev, SignalingEvent::Connected { .. }) {
                return true;
            }
        }
        false
    })
    .await
    .unwrap_or(false);
    if !connected {
        anyhow::bail!("could not connect to signaling");
    }
    println!("guessing as {me} against {host}");

    let caps = Capabilities {
        codecs: vec![VideoCodec::H264],
        max_width: 1920,
        max_height: 1080,
        max_fps: 60,
        relay_audio: true,
    };
    let started = Instant::now();
    let mut sent = 0u64;
    let mut rejected_by_host = 0u64;
    let mut last_report = Instant::now();
    let mut window = 0u64;

    while started.elapsed() < Duration::from_secs(seconds) {
        let session = {
            let mut b = [0u8; 16];
            use ring::rand::SecureRandom;
            rng.fill(&mut b).map_err(|_| anyhow::anyhow!("rng"))?;
            SessionId::from_random(b)
        };
        // A wrong password every time: the point is to make the host work, not
        // to get in.
        let (handshake, offer) =
            ViewerHandshake::start(&rng, session.clone(), me.clone(), host.clone(), "WRONGPW1", vec![], caps.clone())?;
        // Keep the handshake state alive so the cost pattern matches a real
        // attempt (SPAKE2 state, ephemeral keys) even though we never finish it.
        std::hint::black_box(&handshake);
        let payload = encode_binary(&PeerSignal::Offer(offer))?;
        sender
            .send(ClientMessage::Signal { to: host.clone(), session_id: session, payload: payload.into() })
            .await
            .map_err(|_| anyhow::anyhow!("signaling send failed"))?;
        sent += 1;
        window += 1;

        // Drain whatever the host says back, without blocking the loop.
        while let Ok(ev) = events.try_recv() {
            if let SignalingEvent::Signal { payload, .. } = ev
                && let Ok(PeerSignal::Reject(_)) = remoti_proto::decode_binary::<PeerSignal>(payload.as_slice())
            {
                rejected_by_host += 1;
            }
        }

        if last_report.elapsed() >= Duration::from_secs(5) {
            println!(
                "t+{}s: sent {sent} offers, host rejected {rejected_by_host} ({:.1} offers/s in window)",
                started.elapsed().as_secs(),
                window as f64 / last_report.elapsed().as_secs_f64()
            );
            window = 0;
            last_report = Instant::now();
        }
        if pause_ms > 0 {
            tokio::time::sleep(Duration::from_millis(pause_ms)).await;
        }
        tokio::task::yield_now().await;
    }

    let elapsed = started.elapsed().as_secs_f64();
    println!(
        "sent {sent} offers in {elapsed:.1}s ({:.1}/s), {rejected_by_host} rejections seen",
        sent as f64 / elapsed
    );
    cancel.cancel();
    Ok(())
}
