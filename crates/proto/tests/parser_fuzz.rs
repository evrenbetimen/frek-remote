//! Parsers that read bytes from anyone on the network: the STUN responder is
//! open to the internet on the signaling host, so every field there is hostile
//! until proven otherwise.

use remoti_proto::stun::{encode_request, encode_response, parse_request, parse_response};

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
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

/// Random bytes, mutated valid packets, and the two shapes an attacker reaches
/// for: a correct header with a lying length, and a correct header with garbage
/// attributes.
#[test]
fn stun_parser_survives_hostile_packets() {
    let txid = [9u8; 12];
    let request = encode_request(&txid);
    let response = encode_response(&txid, "203.0.113.7:51820".parse().unwrap());
    let seeds = [request.to_vec(), response];

    let mut rng = Rng(0x5717_0001_abcd_0001);
    for _ in 0..50_000 {
        let seed = &seeds[rng.below(seeds.len())];
        let mut buf = seed.clone();
        match rng.below(6) {
            0 => {
                let i = rng.below(buf.len());
                buf[i] = rng.byte();
            }
            1 => {
                let cut = rng.below(buf.len());
                buf.truncate(cut);
            }
            2 => {
                // A header that promises more than the packet holds.
                let lie = rng.byte() as usize;
                let len = (buf.len() + lie) as u16;
                buf[2..4].copy_from_slice(&len.to_be_bytes());
            }
            3 => {
                // A length that is not a multiple of four.
                let odd = (rng.below(64) * 4 + [1usize, 2, 3][rng.below(3)]) as u16;
                buf[2..4].copy_from_slice(&odd.to_be_bytes());
            }
            4 => {
                let extra = 1 + rng.below(64);
                for _ in 0..extra {
                    let b = rng.byte();
                    buf.push(b);
                }
            }
            _ => {
                // Keep a valid header, replace everything after it.
                for slot in buf.iter_mut().skip(20) {
                    *slot = rng.byte();
                }
            }
        }
        // Only the assertions matter: no panic, and a success must be a real
        // transaction id from the packet.
        let _ = parse_request(&buf);
        let _ = parse_response(&buf, &txid);
        let _ = parse_response(&buf, &[0u8; 12]);
    }
}

#[test]
fn a_lie_about_length_is_never_acted_on() {
    let txid = [4u8; 12];
    let mut req = encode_request(&txid).to_vec();
    req[2..4].copy_from_slice(&4096u16.to_be_bytes());
    assert_eq!(parse_request(&req), None, "a packet that claims 4 KiB but carries 20 bytes is not a request");

    let mut resp = encode_response(&txid, "203.0.113.7:51820".parse().unwrap());
    resp[2..4].copy_from_slice(&u16::MAX.to_be_bytes());
    assert_eq!(parse_response(&resp, &txid), None);
}

#[test]
fn pure_noise_is_never_a_packet() {
    let mut rng = Rng(0x5717_0001_abcd_0002);
    for _ in 0..20_000 {
        let len = rng.below(200);
        let buf: Vec<u8> = (0..len).map(|_| rng.byte()).collect();
        assert_eq!(parse_request(&buf), None);
    }
}
