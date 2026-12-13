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
`--audio`, `--select-display <id>`, `--exit-after <seconds>`.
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

### Fault-injection switch

`--decode-fault-after <seconds>` damages the next access unit after N seconds of
a live viewer session (`debugCorruptNext` in the plugin) so the recovery path —
decode error → keyframe request → resumed frames — can be exercised from a
script.
