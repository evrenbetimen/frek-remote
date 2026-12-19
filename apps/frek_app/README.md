# Frek Remote — Flutter shell

The new application layer for Frek Remote, macOS first. It is a native Flutter
window that supervises the existing `remoti-agent` Rust binary as a child process
and speaks its length-prefixed stdio IPC — no FFI bridge, no changes to the
agent's protocol.

```
apps/frek_app
├── lib
│   ├── main.dart                 entry point, agent binary resolution, launch switches
│   └── src
│       ├── agent
│       │   ├── frames.dart       frame reader/writer (mirrors crates/core_engine/src/ipc.rs)
│       │   ├── protocol.dart     typed UiEvent / UiCommand
│       │   └── transport.dart    AgentTransport interface + StdioAgentTransport
│       ├── state
│       │   ├── app_model.dart    the state machine, driven only by agent events
│       │   └── settings.dart     signaling URL + recent-peer history (real files)
│       └── ui
│           ├── app.dart          root widget, scripted dev switches
│           ├── shell.dart        window layout, server dialog, status bar
│           ├── theme.dart        brand colours (#3a4450 / #252b33 / #2fd06a)
│           └── widgets…          host panel, connect form, stage, side rail
├── packages/frek_video/          Swift plugin: VideoToolbox decode → Flutter texture
├── macos
│   ├── Runner/                   the normal Xcode runner (used by `flutter build macos`)
│   └── clt_runner/               programmatic runner for machines without Xcode
├── test/                         unit, widget and (opt-in) real-session tests
└── tool/build_macos_clt.sh       builds a runnable .app with only the Command Line Tools
```

## The transport boundary

`AgentTransport` (`lib/src/agent/transport.dart`) is the seam:

```dart
abstract interface class AgentTransport {
  Stream<UiEvent> get events;
  Stream<VideoFrame> get video;
  Stream<String> get logs;
  Stream<AgentTransportState> get states;
  Future<void> start();
  void send(Map<String, Object?> command);
  Future<void> close();
}
```

`StdioAgentTransport` implements it over a supervised child process: stderr is
forwarded as log lines, a crash restarts the agent with a 0.5–8 s backoff (5
restarts per 60 s), stdin writes are dropped above a 1 MiB backlog, and `close()`
closes stdin — the agent's own shutdown signal — then escalates to SIGTERM and
SIGKILL. A future FFI or mobile transport implements the same interface; nothing
above it changes.

## IPC mapping

| Agent event | Shell state |
| --- | --- |
| `ready` | agent version/platform pills; triggers `permissions.check` |
| `signaling` | "Signaling bağlı/yok" pill, host identity, failure reason |
| `host.ready` | identity + one-time password in the host panel, phase `live` |
| `host.stopped` | phase `off`, clears the host card |
| `session` | session strip + stage (role, state, peer, transport, `ended` clears stats) |
| `video.config` | codec/resolution badge on the stage |
| `stats` | bitrate / fps / RTT / loss tiles |
| `permissions` | Screen Recording and Accessibility rows |
| `control` | the "allow remote control" switch |
| `file` | one transfer row: name, byte count, speed, and the core's verdict |
| `error` | status bar error count, activity log, `ended` on bad credentials |

| UI action | Command |
| --- | --- |
| Erişime aç / kapat | `host.start { allowControl }` / `host.stop` |
| Yeni şifre | `host.rotatePassword` |
| remote-control switch | `host.setControl { allowed }` |
| Bağlan / Bağlantıyı kes | `viewer.connect { deviceId, password, codecs }` / `viewer.disconnect` |
| İzinleri iste | `permissions.request` |
| Anahtar kare | `viewer.requestKeyframe` |
| Dosya gönder (viewer / host) | `viewer.sendFile { path }` / `host.sendFile { path }` |
| a row's cancel button | `file.cancel { id, role }` |
| every second while streaming | `viewer.report { framesDropped, decodeQueue }` |

Unknown event types are ignored rather than fatal, so a newer agent cannot take
the shell down.

## File transfer

The transfer section sits under the session strip and shows one row per transfer:
the direction, the name, the bytes the core reported over the size it reported, a
rate measured between those byte counts (never a guess), and the verdict —
`Kaydedildi · <path>` for a stored file, `Reddedildi`/`Başarısız` with the
receiver's own reason, `İptal edildi` for a cancel. Nothing is optimistic: a row
appears when the core's first `file` event arrives, the bar is indeterminate
until the core reports a total, and pressing cancel only marks the row
"iptal isteniyor…" until the core answers. The controls are deliberately not
keyboard-focusable, so using the panel never takes the keyboard off the stage.

Files are offered with the native `file_selector` panel. Received files go to
`~/Downloads/Frek Remote` (the core's `--recv-dir` default). File transfer needs a
direct QUIC link: when the session is relay-only the panel says so and offers no
send button, instead of starting a transfer the relay would refuse.

## Development

```bash
cd apps/frek_app
flutter pub get
flutter analyze
flutter test                       # unit + widget tests (no binaries needed)

# the agent the shell supervises
cd ../.. && cargo build --release -p remoti-core --bin remoti-agent
```

### Run (the supported path)

```bash
cd apps/frek_app
flutter run -d macos            # or: flutter build macos --debug
open "build/macos/Build/Products/Debug/Frek Remote.app"
```

The Xcode target embeds `remoti-agent` into `Contents/Resources/bin` through the
"Bundle Agent" build phase and signs it, so the `.app` is self-contained.

### Run without Xcode (fallback)

`flutter build macos` needs `xcodebuild`, which the Command Line Tools do not
provide. `tool/build_macos_clt.sh` does the same three steps by hand —
`flutter assemble`, `swiftc`, ad-hoc `codesign` — and bundles the agent. It
writes to `build/macos-clt/` so it never shadows an Xcode build, and it cannot
build CocoaPods plugins, so video decode is only available on the Xcode path:

```bash
cd apps/frek_app
./tool/build_macos_clt.sh debug          # or: release
open "build/macos-clt/Debug/Frek Remote.app"
```

The bundle identifier is `org.frek.remote` and the Dock icon comes from
`assets/branding/tauri/icon.icns`.

### A real local session, end to end

```bash
# 1. signaling + STUN + relay on this machine
./target/release/remoti-signaling \
  --listen 127.0.0.1:18080 --stun-listen 127.0.0.1:13478 \
  --relay-url ws://127.0.0.1:18080/relay --public-stun 127.0.0.1:13478

# 2. the shell, told to host as soon as signaling is up
"apps/frek_app/build/macos/Build/Products/Debug/Frek Remote.app/Contents/MacOS/frek_app" \
  --signaling ws://127.0.0.1:18080/ws --auto-host

# 3. a viewer (any second machine, or a headless agent here)
./target/release/remoti-agent --signaling ws://127.0.0.1:18080/ws \
  --stun 127.0.0.1:13478 --ephemeral-identity \
  connect <kimlik> --password <şifre>
```

### Tests

```bash
flutter test
# the real-session proof (spawns remoti-signaling + remoti-agent):
FREK_E2E=1 flutter test test/real_session_test.dart
```

### Dev switches

`--signaling <url>`, `--agent <path>`, `--capture auto|synthetic`,
`--auto-host`, `--auto-connect <id> --password <pw>`, `--send-file <path>`,
`--audio`, `--select-display <id>`, `--exit-after <seconds>`,
`--frame-trace`.
They call the same model methods the buttons call, so a scripted run is a real
session; `[selfcheck]` lines on stdout record every state transition.

## Video

`packages/frek_video` decodes the agent's H.265/H.264 access units with
`VTDecompressionSession` (realtime mode, NV12 output) and presents them through a
`FlutterTexture`, which the stage paints with a plain `Texture` widget. The
plugin splits Annex-B NALs, keeps the parameter sets (in-band on keyframes,
`hev1`), rebuilds the `CMVideoFormatDescription` when they change, and converts
picture NALs to 4-byte-length AVCC sample buffers. The shell submits at most two
access units in flight and turns decode errors into a throttled
`viewer.requestKeyframe`, so a lost keyframe heals by itself.

The only remaining gap in the session path is **input forwarding**
(`viewer.input`); the shell never sends input commands today.

### Frame-path trace

`--frame-trace` writes one JSON line per second to stderr about what the shell
did with each frame the agent handed over. It is off by default and changes
nothing about decoding or presenting: while it is off every hook it uses is one
boolean test.

The line has the same shape `remoti-agent --log-format json` writes
(`timestamp`, `level`, `target`, `message`, then flat numeric fields), so a
shell line and an agent line can be lined up by timestamp:

```json
{"timestamp":"2026-12-19T17:07:20.881Z","level":"INFO","target":"frek_app::frame_path",
 "message":"shell frame path","recv":46,"submit":46,"decoded":46,"presented":46,
 "coalesced":0,"dropped":0,"drop_before_keyframe":0,"drop_in_flight":0,
 "drop_pending_queue":0,"keyframe_requests":0,"delay_ms_p50":5.47,
 "delay_ms_p95":9.31,"delay_ms_max":10.01,"queue_ms_p50":0.0,"decode_ms_p50":1.04,
 "hold_ms_p50":5.43,"interval_ms_p50":16.69,"interval_ms_max":33.4,
 "in_flight":0,"pending":0}
```

| field | what it is |
| --- | --- |
| `recv` | access units that arrived from the agent (the shell's receive edge) |
| `submit` | access units handed to VideoToolbox |
| `decoded` | pictures VideoToolbox finished |
| `presented` | pictures the engine pulled for a composited frame |
| `coalesced` | pictures a newer one replaced before the engine ever took them |
| `dropped` / `drop_*` | frames the shell refused, split by reason |
| `queue_ms_p50` | receive → submit (waiting for the two-frame window) |
| `decode_ms_p50` | submit → picture |
| `hold_ms_p50` | submit → compositor pull |
| `delay_ms_*` | receive → compositor pull: the sum of the two above |
| `interval_ms_*` | compositor pull → next compositor pull |
| `in_flight` / `pending` | decoder window and pre-creation queue depth |

`presented` and the present timestamps come from
`FlutterTexture.copyPixelBuffer`, which is the only edge where the shell sees
its own picture leave for the screen. A frame that decodes while the window is
occluded is never pulled, so it shows up as `coalesced` rather than `presented`.

What it cannot see: anything before the access unit reaches the shell (grab,
encode, transport, the agent's own receive queue) and anything after the
compositor pull (the display itself). It is not a glass-to-glass measurement —
that needs a camera in front of the screen.

### Fault-injection switch

`--decode-fault-after <seconds>` damages the next access unit after N seconds of
a live viewer session (`debugCorruptNext` in the plugin) so the recovery path —
decode error → keyframe request → resumed frames — can be exercised from a
script.
