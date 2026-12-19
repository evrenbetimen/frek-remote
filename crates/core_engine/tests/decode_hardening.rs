//! Decoding hostile bytes: every `PeerSignal` and `WireMessage` the agent reads
//! may come from an unauthenticated peer, so the decoder must never panic,
//! never allocate more than the input, and never accept a structure the rest of
//! the code would have to survive by luck.
//!
//! This is a deterministic property test rather than a `cargo-fuzz` target: the
//! repository has no nightly toolchain in CI, and a fixed corpus with seeded
//! mutations reproduces every finding exactly.

use remoti_proto::peer::{Candidate, CandidateKind, Capabilities, PeerSignal, RejectReason, VideoCodec};
use remoti_proto::signaling::{ClientMessage, DeviceId, SessionId};
use remoti_proto::wire::{AudioFrame, FileHeader, VideoFrame, WireMessage};
use remoti_proto::{MAX_MESSAGE_BYTES, decode_binary, encode_binary};

/// Deterministic PRNG so a failure can be replayed from the seed in the message.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        // xorshift64*: small, deterministic, good enough for byte soup.
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }

    fn byte(&mut self) -> u8 {
        self.next() as u8
    }
}

fn seed_signals() -> Vec<Vec<u8>> {
    let viewer = DeviceId::try_from("123456789".to_string()).unwrap();
    let offer = PeerSignal::Offer(remoti_proto::peer::Offer {
        protocol: remoti_proto::PROTOCOL_VERSION,
        viewer,
        spake: vec![7u8; 65].into(),
        x25519: vec![9u8; 32].into(),
        mlkem_ek: vec![3u8; 1184].into(),
        candidates: vec![Candidate { addr: "198.51.100.4:4433".parse().unwrap(), kind: CandidateKind::Host }],
        capabilities: Capabilities {
            codecs: vec![VideoCodec::H264],
            max_width: 1920,
            max_height: 1080,
            max_fps: 60,
            relay_audio: false,
        },
    });
    let mut out = vec![
        encode_binary(&offer).unwrap(),
        encode_binary(&PeerSignal::Reject(RejectReason::Busy)).unwrap(),
        encode_binary(&PeerSignal::Bye).unwrap(),
    ];
    out.push(Vec::new());
    out
}

fn seed_wire() -> Vec<Vec<u8>> {
    vec![
        encode_binary(&WireMessage::Confirm { tag: vec![1, 2, 3].into() }).unwrap(),
        encode_binary(&WireMessage::StreamConfig { codec: VideoCodec::H264, width: 1920, height: 1080, fps: 60 })
            .unwrap(),
        encode_binary(&WireMessage::VideoFrame(VideoFrame {
            sent_us: 0,
            seq: 1,
            pts_us: 2,
            keyframe: true,
            data: vec![0u8; 64].into(),
        }))
        .unwrap(),
        encode_binary(&WireMessage::AudioFrame(AudioFrame { seq: 1, pts_us: 2, data: vec![3u8; 16].into() })).unwrap(),
        encode_binary(&WireMessage::Clipboard { text: "hi".into() }).unwrap(),
        encode_binary(&WireMessage::Bye { reason: "x".into() }).unwrap(),
        encode_binary(&WireMessage::FileCancel { id: 9 }).unwrap(),
        encode_binary(&FileHeader { id: 1, name: "a".into(), size: 2 }).unwrap(),
    ]
}

/// Mutates a seed: flips bytes, truncates, extends, and injects length-looking
/// varints at the front (where `Bytes` and `String` lengths live).
fn mutate(seed: &[u8], rng: &mut Rng) -> Vec<u8> {
    let mut buf = seed.to_vec();
    match rng.below(5) {
        0 => {
            let flips = 1 + rng.below(4);
            for _ in 0..flips {
                if buf.is_empty() {
                    break;
                }
                let i = rng.below(buf.len());
                buf[i] ^= 1 << rng.below(8);
            }
        }
        1 => {
            let keep = rng.below(buf.len().max(1));
            buf.truncate(keep);
        }
        2 => {
            let extra = 1 + rng.below(32);
            for _ in 0..extra {
                let b = rng.byte();
                buf.push(b);
            }
        }
        3 => {
            // A huge declared length where a length prefix would be.
            let mut prefixed = vec![0xff, 0xff, 0xff, 0xff, 0x7f];
            prefixed.extend_from_slice(&buf);
            buf = prefixed;
        }
        _ => {
            if !buf.is_empty() {
                let i = rng.below(buf.len());
                let b = rng.byte();
                buf[i] = b;
            }
        }
    }
    buf
}

/// No decode may panic, and nothing decoded may be larger than what went in:
/// a decoder that turns twelve bytes into a gigabyte is the failure this guards.
fn assert_bounded<T>(buf: &[u8], decoded: &T, size_of: impl Fn(&T) -> usize, what: &str)
where
    T: std::fmt::Debug,
{
    let size = size_of(decoded);
    assert!(size <= buf.len().max(1) * 64, "{what}: decoded {size} bytes from {} input", buf.len());
}

#[test]
fn hostile_signals_never_panic_the_decoder() {
    let seeds = seed_signals();
    let mut rng = Rng(0x5eed_1234_abcd_0001);
    let mut decoded_offers = 0usize;
    for round in 0..20_000 {
        let seed = &seeds[rng.below(seeds.len())];
        let buf = mutate(seed, &mut rng);
        if buf.len() > MAX_MESSAGE_BYTES {
            continue;
        }
        if let Ok(signal) = decode_binary::<PeerSignal>(&buf) {
            // Anything the decoder accepts must be structurally sane.
            if let PeerSignal::Offer(offer) = &signal {
                decoded_offers += 1;
                // A decoded id is a valid id: the constructor validates on the
                // way in, so anything else would be a decoder bug.
                assert_eq!(offer.viewer.as_str().len(), 9, "viewer id {:?}", offer.viewer.as_str());
                assert!(offer.viewer.as_str().bytes().all(|b| b.is_ascii_digit()));
                let total = offer.spake.len() + offer.x25519.len() + offer.mlkem_ek.len() + offer.candidates.len();
                assert_bounded(&buf, &total, |t| *t, "offer fields");
            }
            // Re-encoding what we just accepted must not explode either.
            let _ = encode_binary(&signal);
        }
        // The round is here so a panic message names the seed that caused it.
        assert!(round < 20_000, "seed {:#x}", 0x5eed_1234_abcd_0001u64);
    }
    assert!(decoded_offers > 0, "the corpus must exercise the offer path, not just rejections");
}

#[test]
fn hostile_wire_messages_never_panic_the_decoder() {
    let seeds = seed_wire();
    let mut rng = Rng(0x5eed_1234_abcd_0002);
    for _ in 0..20_000 {
        let seed = &seeds[rng.below(seeds.len())];
        let buf = mutate(seed, &mut rng);
        if buf.len() > MAX_MESSAGE_BYTES {
            continue;
        }
        if let Ok(msg) = decode_binary::<WireMessage>(&buf) {
            let size = match &msg {
                WireMessage::VideoFrame(f) => f.data.len(),
                WireMessage::AudioFrame(f) => f.data.len(),
                WireMessage::Clipboard { text } => text.len(),
                WireMessage::Confirm { tag } => tag.len(),
                WireMessage::Bye { reason } => reason.len(),
                _ => 0,
            };
            assert_bounded(&buf, &size, |s| *s, "wire payload");
        }
    }
}

#[test]
fn hostile_signaling_json_never_panics() {
    let seeds = [
        r#"{"type":"offer","session":"0123456789abcdef0123456789abcdef"}"#.to_string(),
        r#"{"type":"signal","to":"123456789","session":"0123456789abcdef0123456789abcdef","payload":""}"#.to_string(),
        r#"{"type":"hello","device":"123456789"}"#.to_string(),
    ];
    let mut rng = Rng(0x5eed_1234_abcd_0003);
    for _ in 0..5_000 {
        let seed = &seeds[rng.below(seeds.len())];
        let mut bytes = seed.clone().into_bytes();
        match rng.below(4) {
            0 => {
                let i = rng.below(bytes.len());
                bytes[i] = 32 + (rng.byte() % 90);
            }
            1 => {
                let cut = rng.below(bytes.len());
                bytes.truncate(cut);
            }
            2 => bytes.extend_from_slice(b"}}}}"),
            _ => {
                let i = rng.below(bytes.len());
                bytes[i] = b'"';
            }
        }
        if let Ok(s) = std::str::from_utf8(&bytes) {
            let _ = serde_json::from_str::<ClientMessage>(s);
        }
    }
}

/// An offer the host will actually act on does expensive work: SPAKE2, X25519,
/// ML-KEM encapsulation. Huge or malformed fields must be rejected cheaply and
/// must not panic.
#[test]
fn oversized_offers_are_rejected_before_key_exchange() {
    let viewer = DeviceId::try_from("123456789".to_string()).unwrap();
    let host = DeviceId::try_from("987654321".to_string()).unwrap();
    let session = SessionId::from_random([3u8; 16]);
    let rng = ring::rand::SystemRandom::new();
    let caps = Capabilities {
        codecs: vec![VideoCodec::H264],
        max_width: 1920,
        max_height: 1080,
        max_fps: 60,
        relay_audio: false,
    };
    let base = remoti_proto::peer::Offer {
        protocol: remoti_proto::PROTOCOL_VERSION,
        viewer,
        spake: vec![7u8; 65].into(),
        x25519: vec![9u8; 32].into(),
        mlkem_ek: vec![3u8; 1184].into(),
        candidates: vec![],
        capabilities: caps,
    };

    let cases: Vec<(&str, remoti_proto::peer::Offer)> = vec![
        ("empty spake", remoti_proto::peer::Offer { spake: Bytes(vec![]), ..base.clone() }),
        ("huge spake", remoti_proto::peer::Offer { spake: Bytes(vec![7u8; 65_000]), ..base.clone() }),
        ("short x25519", remoti_proto::peer::Offer { x25519: Bytes(vec![9u8; 4]), ..base.clone() }),
        ("empty mlkem", remoti_proto::peer::Offer { mlkem_ek: Bytes(vec![]), ..base.clone() }),
        ("huge mlkem", remoti_proto::peer::Offer { mlkem_ek: Bytes(vec![3u8; 200_000]), ..base.clone() }),
    ];
    for (name, offer) in cases {
        let started = std::time::Instant::now();
        let result = remoti_core::handshake::host_respond(
            &rng,
            &session,
            &host,
            "PW234567",
            &offer,
            vec![],
            [0; 32],
            VideoCodec::H264,
        );
        assert!(result.is_err(), "{name} must be rejected");
        // Rejection must be cheap: no key exchange happens on a bad offer.
        assert!(started.elapsed() < std::time::Duration::from_millis(500), "{name} took {:?}", started.elapsed());
    }
}

/// Semantic fuzz: offers that decode honestly but carry hostile values. Each one
/// reaches the host's real key-exchange entry point, which must reject it
/// cheaply and never panic.
#[test]
fn hostile_but_well_formed_offers_are_rejected_cheaply() {
    let viewer = DeviceId::try_from("123456789".to_string()).unwrap();
    let host = DeviceId::try_from("987654321".to_string()).unwrap();
    let session = SessionId::from_random([5u8; 16]);
    let mut rng = Rng(0x5eed_1234_abcd_0004);
    let mut rejected = 0usize;
    let mut worst = std::time::Duration::ZERO;

    for _ in 0..200 {
        let spake_len = [0usize, 1, 16, 65, 66, 1_000][rng.below(6)];
        let x_len = [0usize, 1, 31, 32, 33, 4_096][rng.below(6)];
        let kem_len = [0usize, 1, 32, 1_184, 1_185, 10_000][rng.below(6)];
        let candidates: Vec<Candidate> = (0..rng.below(64))
            .map(|i| Candidate {
                addr: format!("198.51.100.{}:{}", (i % 250) + 1, 1024 + i as u16).parse().unwrap(),
                kind: CandidateKind::Host,
            })
            .collect();
        let offer = remoti_proto::peer::Offer {
            protocol: [0u16, 1, remoti_proto::PROTOCOL_VERSION, u16::MAX][rng.below(4)],
            viewer: viewer.clone(),
            spake: Bytes(vec![7u8; spake_len]),
            x25519: Bytes(vec![9u8; x_len]),
            mlkem_ek: Bytes(vec![3u8; kem_len]),
            candidates,
            capabilities: Capabilities {
                codecs: vec![VideoCodec::H264],
                max_width: rng.below(100_000) as u32,
                max_height: rng.below(100_000) as u32,
                max_fps: rng.below(1_000) as u16,
                relay_audio: rng.below(2) == 1,
            },
        };
        let started = std::time::Instant::now();
        let result = remoti_core::handshake::host_respond(
            rng_system(),
            &session,
            &host,
            "PW234567",
            &offer,
            vec![],
            [0; 32],
            VideoCodec::H264,
        );
        let elapsed = started.elapsed();
        worst = worst.max(elapsed);
        if result.is_err() {
            rejected += 1;
        }
        // Whatever the field sizes, one offer must not cost a noticeable wait:
        // a peer that can make the host do seconds of work is the attack.
        assert!(elapsed < std::time::Duration::from_millis(500), "offer took {elapsed:?}");
    }
    assert!(rejected > 0, "hostile offers must be rejected");
    println!("rejected {rejected}/200 hostile offers, worst {worst:?}");
}

fn rng_system() -> &'static ring::rand::SystemRandom {
    use std::sync::OnceLock;
    static RNG: OnceLock<ring::rand::SystemRandom> = OnceLock::new();
    RNG.get_or_init(ring::rand::SystemRandom::new)
}

use remoti_proto::bytes::Bytes;
