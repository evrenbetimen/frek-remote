//! TCP/WebSocket fallback used when UDP is blocked between the peers.
//!
//! The relay endpoint pairs two authenticated tokens and forwards binary
//! frames verbatim. Each frame is `channel(1) || sealed record`, so the relay
//! only ever handles AES-256-GCM ciphertext it has no keys for.

use std::time::Duration;

use futures_util::{SinkExt as _, StreamExt as _};
use remoti_proto::MAX_MESSAGE_BYTES;
use remoti_proto::wire::Channel;
use tokio::time::{interval, timeout};
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::crypto::RECORD_OVERHEAD;
use crate::transport::{FLUSH_TIMEOUT, LinkKind, RawLink, RawLinkPump, TransportStats, raw_link};

const MAX_FRAME: usize = MAX_MESSAGE_BYTES + RECORD_OVERHEAD + 1;
const STATS_INTERVAL: Duration = Duration::from_millis(250);

#[derive(Debug, thiserror::Error)]
pub enum RelayError {
    #[error("relay websocket: {0}")]
    Ws(Box<tokio_tungstenite::tungstenite::Error>),
    #[error("relay connect timed out")]
    Timeout,
    #[error("invalid relay url")]
    BadUrl,
}

impl From<tokio_tungstenite::tungstenite::Error> for RelayError {
    fn from(e: tokio_tungstenite::tungstenite::Error) -> Self {
        RelayError::Ws(Box::new(e))
    }
}

/// Connects to the relay with a single-use token issued by signaling.
pub async fn connect(url: &str, token: &str, wait: Duration) -> Result<RawLink, RelayError> {
    if !(url.starts_with("wss://") || url.starts_with("ws://")) || token.is_empty() {
        return Err(RelayError::BadUrl);
    }
    if !token.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err(RelayError::BadUrl);
    }
    let sep = if url.contains('?') { '&' } else { '?' };
    let full = format!("{url}{sep}token={token}");
    let mut config = WebSocketConfig::default();
    config.max_message_size = Some(MAX_FRAME);
    config.max_frame_size = Some(MAX_FRAME);
    let (ws, _) = timeout(wait, tokio_tungstenite::connect_async_with_config(full, Some(config), true))
        .await
        .map_err(|_| RelayError::Timeout)??;
    info!("relay tunnel connected (udp unavailable, using tcp fallback)");

    let (link, pump) = raw_link(LinkKind::Relay, CancellationToken::new());
    tokio::spawn(run_pump(ws, pump));
    Ok(link)
}

fn frame(channel: Channel, rec: Vec<u8>) -> Message {
    let mut out = Vec::with_capacity(rec.len() + 1);
    out.push(channel as u8);
    out.extend_from_slice(&rec);
    Message::binary(out)
}

async fn run_pump<S>(ws: tokio_tungstenite::WebSocketStream<S>, pump: RawLinkPump)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    // The relay carries records only. These two ends are dropped right away so a
    // file offer fails immediately with "needs a direct connection" instead of
    // sitting out the stream-open timeout first.
    let RawLinkPump {
        mut control_rx,
        mut video_rx,
        mut audio_rx,
        inbound_tx,
        stats_tx,
        cancel,
        done,
        file_open_rx,
        file_in_tx,
    } = pump;
    drop((file_open_rx, file_in_tx));
    let (mut sink, mut stream) = ws.split();

    let writer = async {
        let mut tick = interval(STATS_INTERVAL);
        // Audio is the smallest and the most time-sensitive channel, so it
        // goes before video: a tunnel that is busy with frames must not make
        // sound arrive late. An empty audio queue clears its sender, and a
        // closed one just stops being a candidate instead of ending the pump.
        let mut audio_open = true;
        loop {
            // `biased`: control first so input never waits, then audio, then
            // whatever video fits.
            tokio::select! {
                biased;
                rec = control_rx.recv() => {
                    let Some(rec) = rec else { return };
                    if sink.send(frame(Channel::Control, rec)).await.is_err() { return }
                }
                rec = audio_rx.recv(), if audio_open => match rec {
                    Some(rec) => {
                        if sink.send(frame(Channel::Audio, rec)).await.is_err() { return }
                    }
                    None => audio_open = false,
                },
                rec = video_rx.recv() => {
                    let Some(rec) = rec else { return };
                    if sink.send(frame(Channel::Video, rec)).await.is_err() { return }
                }
                _ = tick.tick() => {
                    let snapshot = TransportStats { video_backlog: video_rx.len(), ..TransportStats::default() };
                    if stats_tx.send(snapshot).is_err() { return }
                }
            }
        }
    };

    let reader = async {
        while let Some(msg) = stream.next().await {
            let data = match msg {
                Ok(Message::Binary(b)) => b,
                Ok(Message::Close(_)) => return,
                Ok(_) => continue,
                Err(e) => {
                    debug!(error = %e, "relay read failed");
                    return;
                }
            };
            let Some((&tag, rec)) = data.split_first() else { continue };
            let channel = match tag {
                1 => Channel::Control,
                2 => Channel::Video,
                3 => Channel::Audio,
                other => {
                    warn!(tag = other, "unknown relay channel; closing");
                    return;
                }
            };
            let item = (channel, rec.to_vec());
            let sent = match channel {
                Channel::Control => inbound_tx.send(item).await.is_ok(),
                // Drop media rather than stall the shared TCP stream.
                Channel::Video | Channel::Audio => {
                    !matches!(inbound_tx.try_send(item), Err(tokio::sync::mpsc::error::TrySendError::Closed(_)))
                }
            };
            if !sent {
                return;
            }
        }
    };

    tokio::select! {
        _ = cancel.cancelled() => {}
        _ = writer => {}
        _ = reader => {}
    }
    let flush = async {
        while let Ok(rec) = control_rx.try_recv() {
            if sink.send(frame(Channel::Control, rec)).await.is_err() {
                return;
            }
        }
        let _ = sink.close().await;
    };
    let _ = tokio::time::timeout(FLUSH_TIMEOUT, flush).await;
    cancel.cancel();
    done.cancel();
    info!("relay tunnel closed");
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio_tungstenite::tungstenite::Message;
    use tokio_tungstenite::tungstenite::protocol::Role;

    /// The tunnel as the pump sees it: our end driven directly, the peer end
    /// read as WebSocket messages.
    async fn pump_pair() -> (RawLink, tokio_tungstenite::WebSocketStream<tokio::io::DuplexStream>) {
        let (ours, theirs) = tokio::io::duplex(1 << 16);
        let ws = tokio_tungstenite::WebSocketStream::from_raw_socket(ours, Role::Server, None).await;
        let (link, pump) = raw_link(LinkKind::Relay, CancellationToken::new());
        tokio::spawn(run_pump(ws, pump));
        let peer = tokio_tungstenite::WebSocketStream::from_raw_socket(theirs, Role::Client, None).await;
        (link, peer)
    }

    async fn next_frame(peer: &mut tokio_tungstenite::WebSocketStream<tokio::io::DuplexStream>) -> Vec<u8> {
        let msg = timeout(Duration::from_secs(2), peer.next())
            .await
            .expect("the pump went quiet")
            .expect("the pump closed")
            .expect("websocket error");
        match msg {
            Message::Binary(bytes) => bytes.to_vec(),
            other => panic!("expected a binary frame, got {other:?}"),
        }
    }

    /// A relayed session used to be silent: audio records were dropped on the
    /// floor here, so a viewer that fell back to the relay lost sound without
    /// anything saying why.
    #[tokio::test]
    async fn audio_rides_the_relay_tunnel() {
        let (link, mut peer) = pump_pair().await;
        link.audio_tx.send(vec![9, 8, 7]).await.expect("audio queue");
        let bytes = next_frame(&mut peer).await;
        assert_eq!(bytes[0], Channel::Audio as u8, "audio must keep its channel tag");
        assert_eq!(&bytes[1..], &[9, 8, 7], "the record must cross unchanged");
    }

    /// The audio sender closes when capture stops; that must not take the video
    /// and input paths down with it.
    #[tokio::test]
    async fn a_closed_audio_channel_does_not_end_the_tunnel() {
        let (link, mut peer) = pump_pair().await;
        let RawLink { audio_tx, control_tx, .. } = link;
        drop(audio_tx);
        control_tx.send(vec![1, 2, 3]).await.expect("control queue");
        let bytes = next_frame(&mut peer).await;
        assert_eq!(bytes[0], Channel::Control as u8);
        assert_eq!(&bytes[1..], &[1, 2, 3]);
    }
}
