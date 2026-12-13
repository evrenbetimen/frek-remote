//! Frek Remote agent core: capture, encode, end-to-end encrypted QUIC transport
//! with TCP fallback, adaptive rate control and sanitized input injection.

pub mod agent;
pub mod audio;
pub mod capture;
pub mod clipboard;
pub mod color;
pub mod congestion;
pub mod crypto;
pub mod encoder;
pub mod file_transfer;
pub mod frame;
pub mod handshake;
pub mod host;
pub mod identity;
pub mod input;
pub mod ipc;
pub mod network;
pub mod preauth;
pub mod quality;
pub mod relay;
pub mod router;
pub mod signaling;
pub mod stream;
pub mod transport;
pub mod viewer;
