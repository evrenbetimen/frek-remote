# Core API gaps for a native shell

The Rust core (`crates/core_engine`) is complete enough to drive a desktop app end to end — the
Electron shell does it today — but the boundary it exposes was shaped by one consumer: an Electron
main process that can decode video in its renderer, ack frames from JavaScript, and call macOS APIs
directly. Every new shell (Rust + Tauri, a native toolkit, a CLI inspector) has to fill the same gaps
on its side, and each will fill them slightly differently.

This document records those gaps so they can be closed once, in the core, instead of being
reimplemented per frontend. It is framework-independent: nothing here assumes Tauri, GPUI, Electron
or a particular decoder.

Current crate/binary names are still `remoti-*`; a separate unit renames them (see
[`rebrand-inventory.md`](rebrand-inventory.md)). File paths below use today's names.

## The boundary today

`crates/core_engine/src/ipc.rs` defines a length-prefixed stdio protocol:

```
frame := len: u32 LE (kind + payload) | kind: u8 | payload
kind 0x01 = JSON  UiCommand (shell → agent) / UiEvent (agent → shell)
kind 0x02 = video access unit
            pts_us: u64 | seq: u32 | flags: u8 (bit0 keyframe) | codec: u8 | reserved: u16 | data
```

Commands: `host.start`, `host.stop`, `host.rotatePassword`, `host.setControl`, `viewer.connect`,
`viewer.disconnect`, `viewer.input`, `viewer.requestKeyframe`, `viewer.report`,
`permissions.check`, `permissions.request`, `shutdown`.

Events: `ready`, `signaling`, `host.ready`, `host.stopped`, `session`, `video.config`, `control`,
`displays`, `clipboard`, `audio`, `stats`, `permissions`, `input.available`, `error`.

Three of those exist so a shell never has to guess: `displays` (what the host can capture and which
one it is capturing, re-announced after every selection change), `clipboard` (one value that actually
crossed the link, with its direction and size), and `input.available` (whether this machine can inject
remote input at all).

The shell must supply the rest itself: decoding, video flow control, macOS TCC prompting,
settings persistence, and a peer list. The JS shell does this in
`apps/desktop/electron/{framing,agent,main}.ts` and `apps/desktop/shared/protocol.ts`; a second
implementation already exists in the GPUI spike branch (`crates/frek-app/src/protocol.rs`), which is
the duplication this document exists to stop.

## Gaps

### 1. `UiEvent` cannot be deserialized and `UiCommand` cannot be serialized

**Need.** A shell reads events and writes commands; the types should round-trip.

**Today.** `UiCommand` derives only `Deserialize` (`crates/core_engine/src/ipc.rs:27`) and `UiEvent`
only `Serialize` (`ipc.rs:95`), because the agent is the only consumer of one and the only producer
of the other. `SessionRole`/`SessionState` (`ipc.rs:79,86`) and `LinkKind`
(`crates/core_engine/src/transport.rs:25`) also derive `Serialize` only. Worse, two event fields are
borrowed statics — `VideoConfig { codec: &'static str }` and `Error { code: &'static str }` — so they
cannot be deserialized at all.

**Proposed.** Derive `Serialize + Deserialize` on `UiCommand`, `UiEvent`, `SessionRole`,
`SessionState` and `LinkKind`; change the `&'static str` fields to `String` (or to the existing
`VideoCodec` and a `#[non_exhaustive]` error-code enum). Add a round-trip test
(`serde_json::from_str::<UiEvent>(&serde_json::to_string(&event)?)` over every variant).

**Effect.** Deletes the mirrored protocol file in every shell (`shared/protocol.ts`,
`protocol.rs`) and its hand-written string matching, and removes a whole class of silent drift
between the Rust and TypeScript definitions.

**Size.** S (one file, no wire change — the JSON shape stays identical).

### 2. Framing helpers exist only on the agent side

**Need.** Shells need to encode a command and decode a frame.

**Today.** `read_loop`/`write_loop` are public but consume the agent's ends (they take
`Receiver<UiCommand>` / `UiOutputs`); the frame writer is private (`ipc.rs:250`), and there is no
public video decoder. So both shells reimplement the byte layout — `apps/desktop/electron/framing.ts`
and the GPUI branch's `protocol.rs` — including the `MAX_FRAME` guard and the 16-byte video header.

**Proposed.**

```rust
pub fn encode_command(cmd: &UiCommand) -> Vec<u8>;
pub enum Frame { Event(UiEvent), Video(VideoPacket) }
pub fn decode_frame(buf: &[u8]) -> Result<Frame, FrameError>;
```

with the existing `KIND_*` and `MAX_FRAME` constants and a test per frame kind. The agent's own
loops then sit on the same helpers.

**Effect.** One place to change if the header ever grows (for example a display id or a decode
capability flag); shells become ~5 lines instead of ~60.

**Size.** S.

### 3. No decoded-frame path

**Need.** Video arrives as encoded access units (H.264/H.265/AV1, Annex B / OBU). A shell must
decode them, or get frames in a form it can present.

**Today.** Electron gets decoding for free from WebCodecs in the renderer
(`apps/desktop/src/renderer/lib/videoDecoder.ts`). A Rust or Tauri shell has to bring a decoder:
VideoToolbox `VTDecompressionSession` on macOS (H.264/H.265; hardware AV1 only on M3 and later, so
M1/M2 Macs need dav1d), Media Foundation on Windows (H.264/H.265), and software backends for the rest
— OpenH264's decoder API for H.264 and dav1d for AV1. Note that the core's `rav1e` dependency is an *encoder* only; it cannot turn
received access units into frames. The core already owns the encoders
(`crates/core_engine/src/encoder/`) but not the decoders.

**Where it bites, by stack.** Tauri on macOS/Windows keeps WebCodecs (WKWebView / WebView2), so it
can stay with encoded frames; a native GPU surface, a Linux WebKitGTK shell, or any headless
recording/probe tool cannot.

**Proposed.** `remoti_core::decode` with a small trait and per-platform backends:

```rust
pub trait VideoDecoder {
    fn configure(&mut self, config: &VideoConfig) -> Result<()>;
    fn decode(&mut self, au: &VideoPacket) -> Result<Option<DecodedFrame>>; // BGRA or NV12
}
```

`DecodedFrame { pts_us, width, height, stride, pixels: Bytes }` reuses `remoti_proto::bytes`. Keep it
optional behind a cargo feature so the shell can opt out when the webview decodes.

**Size.** L, and the riskiest item: hardware decode sessions, mid-stream parameter-set changes
already handled on the host side, and no test machine with a real GPU-accelerated peer yet.

### 4. No video backpressure contract over IPC

**Need.** A shell that cannot keep up should slow the agent, not just drop frames.

**Today.** The core already has a feedback loop between agent and host, but it fires *after* a frame
is lost to the shell. `UiSink::video` uses `try_send` (`ipc.rs:190`), so when the 4-slot
`VIDEO_QUEUE` is full it rejects the **incoming** frame; `viewer::stream_loop` counts that rejection
(`viewer.rs:352`), requests a keyframe immediately, and rolls the count into the periodic
`WireMessage::ReceiverReport` (`viewer.rs:422`) that the host's rate controller consumes
(`host.rs:338`). What is missing is the window
*before* that point: Electron keeps at most 6 frames in flight with its own ack on a message port
(`apps/desktop/electron/main.ts:17,69`) so its renderer never builds a backlog. A new shell has no
such signal over the IPC, so it either reimplements the window or renders with growing latency until
the queue overflow drops frames.

**Proposed.** Two additions, both optional for the shell:

- `UiCommand::ViewerAck { seq: u32 }` — the shell confirms it consumed a frame; the agent holds at
  most N unacked frames and stops feeding the queue past that, instead of relying on overflow.
- Document `viewer.report { frames_dropped, decode_queue }` as the shell-side half of that loop (it
  is the UI command that feeds `WireMessage::ReceiverReport`) so shells do not skip it.

**Effect.** Makes latency behaviour a property of the core instead of whichever shell is on top.

**Size.** S/M.

### 5. No peer or host directory anywhere

**Need.** Every remote-desktop shell wants a list: "my other machines", "recent peers", "who is
online". The Electron shell has no such list at all; the GPUI spike invented a local
`recent-hosts.json`, which is a stand-in, not a directory.

**Today.** `crates/proto/src/signaling.rs` has no device enumeration or presence message, and
`services/signaling` does not keep a registry that clients can query. Device ids are derived from the
Ed25519 key (`crates/core_engine/src/identity.rs`), so a directory is technically possible without new
identity work.

**Proposed.** Either

- a signaling `ClientMessage::ListDevices` / `ServerMessage::Devices { .. }` (only for devices the
  caller has previously completed a session with, to avoid turning signaling into a public phone
  book), surfaced as `UiEvent::Peers`; or
- local-only discovery over mDNS for LAN peers, surfaced the same way.

Until then, a shell must label its list as local history, never as liveness.

**Size.** M (protocol + service + privacy decision).

### 6. Permission prompts cannot be completed from the IPC alone

**Need.** A shell must be able to get the user from "missing permission" to "granted".

**Today.** `permissions.request` calls `capture::request_permission()` and then re-reports status
(`crates/core_engine/src/agent.rs:157`). That requests Screen Recording but does **not** prompt for
Accessibility; Electron separately calls `systemPreferences.isTrustedAccessibilityClient(true)`
(`apps/desktop/electron/main.ts:147`) before forwarding the command. A new shell that just forwards
`permissions.request` leaves Accessibility unresolved, and hosting silently degrades to a null input
injector. There is also no way to open the relevant System Settings pane from the IPC.

**Proposed.** Make `permissions.request` prompt for both permissions on macOS (call
`AXIsProcessTrustedWithOptions` with the prompt option), and add either
`UiCommand::PermissionsOpenSettings { kind: Screen | Accessibility }` or a `settingsUrl: &'static str`
field on the `permissions` event so a shell can deep-link with its own OS integration.

**Size.** S.

## Not gaps, but worth recording

- **`agent::run(AgentConfig, UiSink, Receiver<UiCommand>, CancellationToken)` is public**
  (`crates/core_engine/src/agent.rs:78`). A shell *can* embed the agent in-process instead of spawning
  `remoti-agent`. The recommendation stays the subprocess: crash isolation between UI and codecs, and
  `remoti-agent host` installable on machines that only share their screen. If a shell does embed it,
  gaps 1, 2 and 4 still apply — they are about the message types, not the transport.
- **The frame layout is versionless.** There is no protocol version in the IPC, so a mismatched
  shell/agent pair fails at parse time. A `UiEvent::Ready { version }` exists; shells should compare
  it and refuse to run against an incompatible agent.

## Suggested order

1. Gap 2 (framing helpers) and gap 1 (serde round-trip) — small, unblock every shell, deletable code
   afterwards.
2. Gap 6 (permission parity) — small, and currently a real functional hole for any non-Electron shell.
3. Gap 4 (backpressure) — small, prevents latency bugs that are hard to retro-fit.
4. Gap 3 (decoded frames) — only when a native-GPU or Linux shell is actually scheduled.
5. Gap 5 (directory) — product decision first (privacy of a device list), then protocol.

## How to verify a change here

- Unit tests per frame kind and per event variant in `crates/core_engine/src/ipc.rs`
  (`cargo test -p remoti-core ipc`).
- A recorded-session harness: capture a real session's frames to a file, replay them through
  `decode_frame`/`encode_command` in a test, so a shell's parser can be checked without a peer.
- The existing in-process end-to-end tests (`crates/core_engine/tests/`) already prove the session
  path; keep them green when touching the IPC types.
