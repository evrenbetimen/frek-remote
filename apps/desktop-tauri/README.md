# Frek Remote — Tauri 2 shell

The shipping shell for Frek Remote will be this Tauri 2 app. It hosts the **existing React
renderer from `apps/desktop`** in a WKWebView (no renderer rewrite) and supervises the same
`remoti-agent` binary over the same length-prefixed stdio IPC that the Electron main process uses.
Electron is retired only after this shell reaches parity.

```
apps/desktop/
  src/renderer/**          React UI (shared, unchanged)
  electron/*               Electron main + preload (legacy shell)
apps/desktop-tauri/
  src-tauri/src/main.rs    window, commands, settings, privacy panes
  src-tauri/src/agent.rs   remoti-agent supervision (spawn, restart, stop, flow control)
  src-tauri/src/framing.rs stdio frame reader/writer (unit-tested)
  src-tauri/src/settings.rs signaling URL rules and the settings file
  src-tauri/src/shim.js    injected bridge: window.remoti + the video channel
```

## Dev

Prerequisites: Rust 1.85+, Node 20+, and **full Xcode is not required** on macOS.

```sh
# once per checkout
cargo build -p remoti-core --bin remoti-agent     # builds target/debug/remoti-agent
npm --prefix apps/desktop install
npm --prefix apps/desktop-tauri install

# run the shell (vite dev server + Tauri window)
cd apps/desktop-tauri
npm run dev
```

`npm run dev` starts Vite on `127.0.0.1:5173` (`apps/desktop/vite.config.ts`), builds
`apps/desktop-tauri/src-tauri` and opens the window. The agent is resolved in this order:
`$REMOTI_AGENT_PATH`, the bundled `<Resources>/bin/remoti-agent`, `target/release/remoti-agent`,
`target/debug/remoti-agent`.

To try a session against a local server:

```sh
cargo run -p remoti-signaling                                  # ws://127.0.0.1:8080/ws
target/debug/remoti-agent --signaling ws://127.0.0.1:8080/ws host    # prints ID + password
```

Then open **Sunucu** in the app, set `ws://127.0.0.1:8080/ws`, and connect to that ID.

## How the renderer is bridged

The renderer talks to `window.remoti` (typed in `apps/desktop/shared/protocol.ts`) and expects a
video `MessagePort`. Both are provided by `src-tauri/src/shim.js`, injected as a Tauri
initialisation script before the page loads:

| Renderer call | Tauri side |
|---|---|
| `remoti.send(cmd)` | command `send_command` → `UiCommand` JSON into the agent's stdin |
| `remoti.onEvent(fn)` | `remoti:event` event channel + a one-shot `shell_ready` replay of state events |
| video `MessagePort` | `pull_video` long-poll returns the agent's 16-byte video header + Annex B payload as an `ArrayBuffer`; the shim posts it into a JS `MessageChannel` like the preload does |
| `getSignalingSettings` / `setSignalingUrl` | commands `get_settings` / `set_signaling` (same normalization and file format as Electron) |
| `openPrivacySettings(kind)` | command `open_privacy` → `x-apple.systempreferences:...` |

Flow control is demand-driven: exactly one frame is in flight, and the next `pull_video` is only
issued after the renderer acks the previous packet (the same ack the Electron main process uses).
If the webview falls behind, `agent.rs` drops the frame and requests a keyframe instead of growing a
queue.

The only renderer changes are additive: `connect-src` in `apps/desktop/src/renderer/index.html`
gains `ipc: http://ipc.localhost` (Tauri's command transport) and `apps/desktop/package.json` gains
a `build:renderer` script.

## Verifying the video path without a second machine

`src-tauri/src/shim.js` carries a development-only self check: with
`FREK_SELFTEST_ID` / `FREK_SELFTEST_PASSWORD` set (read in debug builds only), the window drives a
real `viewer.connect` through the same bridge the UI uses, waits for the canvas to carry real pixels,
and writes `report.json` plus `canvas.png` to `$FREK_SELFTEST_OUT`. With a `remoti-agent host`
running on a local signaling server this is end-to-end proof (agent → stdio → Tauri → shim →
WebCodecs → canvas) on a single machine:

```sh
cargo run -p remoti-signaling                                   # ws://127.0.0.1:8080/ws
target/debug/remoti-agent --signaling ws://127.0.0.1:8080/ws host   # note ID + password
cd apps/desktop-tauri
FREK_SELFTEST_ID=... FREK_SELFTEST_PASSWORD=... FREK_SELFTEST_OUT=/tmp/out npm run dev
```

The report lists the event sequence (`session:connecting` → `session:connected` → `video.config`),
the delivered frame count, frames/second over three seconds, and the canvas statistics (mean
luminance, distinct colours); `canvas.png` is what the window actually displayed.

## macOS permissions

Screen Recording and Accessibility are still requested by the agent, and macOS attributes them to
the bundle that launched it (`org.frek.remote`). The usage strings live in
`src-tauri/Info.plist`. A developer build started from a terminal inherits the terminal's grants,
so use the packaged `.app` when testing permissions for real.

## Packaging

`npm run build` produces `target/release/bundle/macos/Frek Remote.app` and a dmg (ad-hoc signed
unless a Developer ID is configured). The agent binary is not bundled yet — see the report in the
captain artifacts for what is missing before a release build.
