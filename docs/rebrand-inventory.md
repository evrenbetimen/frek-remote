# Rebrand inventory: Remoti → Frek Remote

The product is now **Frek Remote**, owned by [frek.org](https://frek.org). The GitHub repository is
`evrenbetimen/frek-remote` (renamed from `evrenbetimen/remoti`; GitHub redirects the old URL).

This document has two jobs:

1. record which user-facing surfaces now say Frek Remote, and which values were deliberately kept;
2. be the work list for the follow-up unit that renames the crates, binaries and identifiers.

Scope rule for this first unit: **no functional change, no dependency change, no build-output path
change.** Crate names, binary names, the Electron app's internals and the Rust data directory are
untouched.

## 1. Surfaces that now say Frek Remote

| Surface | File | Change |
|---|---|---|
| README title, intro, badges | `README.md:1-15` | `# Frek Remote`, product paragraph, CI + Release badges on the new slug, link to this file |
| Installer/product name | `apps/desktop/package.json:3` | `productName: "Frek Remote"` (drives the `.app`/`.exe` name, the macOS menu bar title, and the native About panel) |
| App bundle identifier | `apps/desktop/package.json:39` | `appId: "org.frek.remote"` |
| Installer artefact names | `apps/desktop/package.json:43` | `FrekRemote-${version}-${os}-${arch}.${ext}` (no space, so paths stay shell-safe) |
| Package description / author / homepage | `apps/desktop/package.json:6,7,11` | Frek Remote description, `author { "name": "Frek", "url": "https://frek.org" }`, `homepage: "https://frek.org"` |
| macOS permission prompts | `apps/desktop/package.json:63,64` | `NSScreenCaptureUsageDescription`, `NSAppleEventsUsageDescription` say "Frek Remote needs …" |
| Window title | `apps/desktop/electron/main.ts:106` | `title: 'Frek Remote'` |
| Window/tab title | `apps/desktop/src/renderer/index.html:10` | `<title>Frek Remote</title>` |
| In-app brand (top bar) | `apps/desktop/src/renderer/App.tsx:22` | `<span className="brand">Frek Remote</span>` |
| Agent-stopped banner | `apps/desktop/src/renderer/state.ts:59` | "Frek Remote servisi durdu. Uygulamayı yeniden başlatın." |
| Server-address validation hint | `apps/desktop/electron/settings.ts:25` | example URL is now `wss://signal.frek.org/ws` |
| TCC guidance in capture errors | `crates/core_engine/src/capture/{mod,macos,sck}.rs:76,38,187` | "grant Screen Recording to Frek Remote in System Settings > Privacy & Security" |
| TCC guidance in input errors | `crates/core_engine/src/input/macos.rs:33` | "grant Accessibility to Frek Remote …" |
| Agent CLI help | `crates/core_engine/src/main.rs:23` | `about = "Frek Remote native agent"` |
| Signaling CLI help | `services/signaling/src/main.rs:14` | `about = "Frek Remote signaling, STUN and relay service"` |
| Default signaling endpoint | `crates/core_engine/src/main.rs:26`, `apps/desktop/electron/main.ts:15` | `wss://signal.frek.org/ws` (was `wss://signal.remoti.app/ws`; see §2.1) |
| Rustdoc product name | `crates/{proto,core_engine}/src/{lib,stun}.rs`, `services/signaling/src/lib.rs` | doc headers say Frek Remote |
| Crate descriptions | `crates/proto/Cargo.toml:3`, `crates/core_engine/Cargo.toml:3`, `services/signaling/Cargo.toml:3` | descriptions say Frek Remote; package *names* unchanged |
| Repository metadata | `Cargo.toml:10` | `repository = "https://github.com/evrenbetimen/frek-remote"` |

Not applicable, checked and found absent: there is **no custom URL scheme** (no
`app.setAsDefaultProtocolClient`, no `remoti://` handler anywhere), **no About window** in the app
(Electron's native panel takes `productName`), **no Dockerfile or container image**, and **no CI
workflow name** containing the product name (`CI`, `Release`).

## 2. Values deliberately kept

Each of these would break an existing install, an existing deployment, or peer interop. They are
listed in §3 with their follow-up step.

### 2.1 Default signaling hostname

`wss://signal.remoti.app/ws` → `wss://signal.frek.org/ws`. Verified with DNS: neither
`signal.remoti.app` nor `signal.frek.org` currently resolves (`remoti.app` is a parked page, `frek.org`
is live on Cloudflare), so no working default exists today and the swap cannot regress an install that
relies on the built-in default. `signal.frek.org` must be provisioned before the next release;
users who saved their own server address are unaffected.

### 2.2 Rust data directory (device identity)

`crates/core_engine/src/identity.rs:101-118` resolves the agent's data directory in this order:

| Platform | Path |
|---|---|
| any, override | `$REMOTI_DATA_DIR` |
| Windows | `%APPDATA%\Remoti` |
| macOS | `~/Library/Application Support/Remoti` |
| Linux | `$XDG_DATA_HOME/remoti`, `~/.local/share/remoti` |
| fallback | `.remoti` |

This directory holds `identity.key` — the Ed25519 key the 9-digit device id is derived from. Pointing
the agent at `Frek Remote` without a migration would silently mint a new device id, so every paired
peer's saved code stops working. Kept as is; §4 step 4 does a one-time migration.

### 2.3 Electron userData directory

Electron derives `app.getPath('userData')` from `productName`, so rebranding the product moved
`settings.json` (the saved signaling address) from `…/Remoti` to `…/Frek Remote`.
`apps/desktop/electron/main.ts:12-14` pins the legacy directory:

```ts
app.setPath('userData', path.join(app.getPath('appData'), 'Remoti'));
```

This is the only line of code in this PR that runs; it preserves existing settings and keeps new
installs on the same path as old ones. §4 step 4 folds it into a real migration to a `Frek Remote`
directory.

### 2.4 `REMOTI_*` environment variables

25 occurrences across 8 files: `REMOTI_SIGNALING_URL`, `REMOTI_STUN`, `REMOTI_CODEC`,
`REMOTI_DATA_DIR`, `REMOTI_FORCE_RELAY`, `REMOTI_PASSWORD`, `REMOTI_LOG`, `REMOTI_LISTEN`,
`REMOTI_STUN_LISTEN`, `REMOTI_RELAY_URL`, `REMOTI_PUBLIC_STUN`, `REMOTI_JSON_LOGS`,
`REMOTI_DEV_SERVER`, `REMOTI_AGENT_PATH`, `REMOTI_FAKE_LOG`. These are operator- and CI-visible
config keys; a hard rename breaks deployment scripts and the desktop dev flow. Kept; §4 step 3 adds
`FREK_*` aliases with deprecation.

### 2.5 Wire, crypto and interop constants

| Constant | Value | File |
|---|---|---|
| QUIC ALPN | `remoti/1` | `crates/core_engine/src/network.rs:42` |
| TLS server name | `remoti.peer` | `crates/core_engine/src/network.rs:43` |
| Signaling auth context | `remoti/signal-auth/v1` | `crates/proto/src/signaling.rs:12` |
| Session transcript label | `remoti/handshake/v1` | `crates/core_engine/src/handshake.rs:40` |
| HKDF info labels | `remoti key v2h`, `remoti key h2v`, `remoti confirm viewer`, `remoti confirm host` | `crates/core_engine/src/handshake.rs:199-202` |
| Injected-event marker | `RMTI` (`dwExtraInfo`) | `crates/core_engine/src/input/windows.rs:20` |

Peers and deployed signaling servers negotiate on these strings. Renaming any of them is a protocol
version bump, not a find-and-replace: an updated client would fail to connect to an un-updated server
and to every un-updated peer. `PROTOCOL_VERSION` is currently `2`, so the rename belongs in a `3` bump
with both ends shipped together.

## 3. Inventory of remaining occurrences

197 occurrences of `remoti`/`Remoti`/`REMOTI` (case-insensitive) in 46 tracked files. Counts are
line counts per file.

### 3.1 Crate and package names — mechanical

Recommendation: `remoti-proto` → `frek-proto`, `remoti-core` → `frek-core`,
`remoti-signaling` → `frek-signaling`.

| File | Lines | What |
|---|---|---|
| `Cargo.toml:13` | 1 | workspace dep key `remoti-proto` |
| `crates/proto/Cargo.toml:2` | 1 | `name = "remoti-proto"` |
| `crates/core_engine/Cargo.toml:2,27` | 2 | `name = "remoti-core"`, dep `remoti-proto` |
| `services/signaling/Cargo.toml:2,18,34` | 3 | `name = "remoti-signaling"`, deps `remoti-proto`, `remoti-core` |
| `Cargo.lock:1724,1747,1764,1775,1782,1783` | 6 | lock entries — regenerate, do not hand-edit |
| `README.md:79,82,84,87,94,141` | 6 | `-p`/`--bin` commands and feature list |

Risk: low, but it must land atomically with §3.2 and §3.3, because `release.yml` builds by package
name and packages by binary path.

### 3.2 Rust crate identifiers in code — mechanical (large)

`remoti_proto` in **63 lines / 27 files**, `remoti_core` in **12 lines / 2 files**, `remoti_signaling`
in **4 lines / 2 files**. These are `use remoti_proto::…` imports plus a few fully-qualified paths
(e.g. `crates/core_engine/src/viewer.rs:62,86,196,267`, `crates/core_engine/src/agent.rs:322,329`).

| File | Lines |
|---|---|
| `crates/core_engine/src/viewer.rs` | 10 |
| `crates/core_engine/src/host.rs` | 6 |
| `crates/core_engine/src/agent.rs` | 6 |
| `crates/core_engine/src/handshake.rs` | 5 |
| `crates/core_engine/src/transport.rs` | 4 |
| `crates/core_engine/src/network.rs` | 4 |
| `crates/core_engine/src/signaling.rs` | 3 |
| `services/signaling/src/ws.rs` | 3 |
| `crates/core_engine/src/{ipc,router,relay}.rs` | 2 each |
| `crates/core_engine/src/{stream,identity,crypto,main}.rs`, `input/{macos,sanitize,windows}.rs`, `encoder/{av1,mod,openh264,videotoolbox,mediafoundation}.rs` | 1 each |
| `services/signaling/src/{stun,state,relay}.rs` | 1 each |
| `services/signaling/tests/e2e.rs` | 10 |
| `crates/core_engine/src/main.rs` | 5 (`remoti_core::…`) |

Risk: low and fully compiler-checked. The only subtlety: renaming the `lib` target name
(`crates/core_engine/Cargo.toml:10`, `name = "remoti_core"`) changes the `libremoti_core` artefact
name, and `services/signaling/Cargo.toml:34` depends on `remoti-core` by path, so both move together.

### 3.3 Binary names — mechanical, but touches CI and packaging

`remoti-agent` (16 lines / 7 files) and `remoti-signaling`.

| File | Lines | What |
|---|---|---|
| `crates/core_engine/Cargo.toml:14` | 1 | `[[bin]] name = "remoti-agent"` |
| `services/signaling/Cargo.toml:14` | 1 | `[[bin]] name = "remoti-signaling"` |
| `crates/core_engine/src/main.rs:1,3,4,5,23` | 5 | doc header + clap `#[command(name = "remoti-agent")]` |
| `services/signaling/src/main.rs:1,14` | 2 | doc header + clap name |
| `.github/workflows/release.yml:40,98,114,118,120` | 5 | build `--bin`, codesign path, tarball name `remoti-signaling-…` |
| `apps/desktop/package.json:54,55` | 2 | `extraResources` filter (`remoti-agent`, `remoti-agent.exe`) |
| `apps/desktop/electron/agent.ts:37` | 1 | `resolveAgentBinary` exe name |
| `apps/desktop/electron/agent.test.ts:28` | 1 | fixture temp-dir prefix |
| `README.md:20,82,84,86,141` | 5 | tree diagram and commands |

Risk: medium — this is the one group where a missed reference is not caught by the compiler: the
desktop app resolves the binary by string at runtime, and `release.yml` signs a hardcoded path. Rename
`Cargo.toml`, `release.yml`, `extraResources` and `agent.ts` in the same commit, then run
`npm run package` once to prove the packaged app finds its agent.

### 3.4 Rust internal identifiers — mechanical, no interop impact

| File:line | Value | Note |
|---|---|---|
| `crates/core_engine/src/stream.rs:62` | thread name `remoti-capture` | debugger/profiler label |
| `crates/core_engine/src/host.rs:243` | thread name `remoti-input` | |
| `crates/core_engine/src/main.rs:103` | tokio thread name `remoti-rt` | |
| `crates/core_engine/src/encoder/mediafoundation.rs:140` | thread name `remoti-mf-probe` | |
| `crates/core_engine/src/capture/sck.rs:208` | DispatchQueue label `app.remoti.capture` | |
| `crates/core_engine/src/capture/sck.rs:102` | ObjC class `RemotiScreenCaptureOutput` | `#[name = …]` in the `define_class!` macro |
| `crates/core_engine/src/identity.rs:129` | temp dir prefix `remoti-id-test-` | test only |
| `crates/core_engine/src/input/windows.rs:7,20` | `RMTI` marker + comments | see §2.5 |

Risk: low. The ObjC class name is worth renaming carefully (it is registered with the runtime) but is
a one-line change.

### 3.5 TypeScript identifiers and channels — mechanical

| File:line | Value |
|---|---|
| `apps/desktop/package.json:2`, `apps/desktop/package-lock.json:2,8` | npm name `@remoti/desktop` |
| `apps/desktop/shared/protocol.ts:74,85` | `window.remoti` doc + `interface RemotiBridge` |
| `apps/desktop/electron/preload.ts:32` | `contextBridge.exposeInMainWorld('remoti', …)` |
| `apps/desktop/electron/preload.ts:11,15,17,21,24,27,36,37` and `apps/desktop/electron/main.ts:62,90,124,141,156,161,183` | IPC channel names `remoti:command`, `remoti:event`, `remoti:video-port`, `remoti:open-privacy`, `remoti:settings:get`, `remoti:settings:set-signaling` |
| `apps/desktop/src/renderer/lib/bridge.ts:1,5,9,19` | `RemotiBridge`, `window.remoti`, `remoti:video-port` |
| `apps/desktop/electron/preload.ts:7`, `agent.ts:38`, `agent.test.ts:11,35` | `RemotiBridge` import, `REMOTI_AGENT_PATH`, `REMOTI_FAKE_LOG` |
| `apps/desktop/electron/settings.test.ts:37` | temp-dir prefix `remoti-settings-` |

Risk: low, and type-checked, but the channel strings exist in three files at once (main, preload,
renderer) — one commit or the app breaks at runtime while `tsc` stays green.

### 3.6 File and directory names — none left

No tracked file or directory contains `remoti` in its name (`git ls-files | grep -i remoti` is empty),
so there is nothing to `git mv`. The only naming casualty was the repository slug, already renamed to
`evrenbetimen/frek-remote`.

### 3.7 CI workflow names — nothing to rename

Workflow `name:` fields are `CI` and `Release`. Remaining `remoti` in `.github/workflows/release.yml`
is limited to the binary paths and the tarball name in §3.3. The release job globs
`release/*.exe|*.dmg|*.zip` and finds the `.app` by `find -name '*.app'`, so renaming the artefact does
not break publishing.

### 3.8 Docker and container image names — none

The repository has no `Dockerfile`, no compose file and no image references.

### 3.9 Documentation and comments — mechanical

`README.md` keeps 14 `remoti` mentions, all of them command lines, binary paths or the tree diagram
(the product-facing name, intro, badges and the `.app` path are already updated), plus the intentional
"Naming" note pointing here. Rust doc comments in `crates/core_engine/src/main.rs` and
`services/signaling/src/main.rs` describe the binaries and move with §3.3.

## 4. Ordered follow-up rename plan

Each step is a separate PR against `main` (or one PR if it is done in a quiet window). Steps 1-3 must
land together, because CI and packaging cross-reference all three.

1. **Crate rename.** Rename the three package names and the `lib` target name; rewrite the `use`
   statements (§3.2, 79 lines / 31 files); regenerate `Cargo.lock`; update the `README` commands.
   Update `Cargo.toml` workspace dependency keys. Verify `cargo clippy --workspace --all-targets -D
   warnings` and `cargo test --workspace`.
2. **Binary rename.** `remoti-agent` → `frek-agent`, `remoti-signaling` → `frek-signaling`: the
   `[[bin]]` blocks, the clap names, `release.yml` (build, codesign, tarball), the `extraResources`
   filter, and `resolveAgentBinary`. Verify with `npm run package` on macOS and a smoke run of
   `frek-agent ipc` over stdio from the packaged app.
3. **Environment variables.** Teach every flag to read `FREK_*` with `REMOTI_*` as a fallback and log
   one deprecation warning per legacy variable. Keep the old names through at least one release, then
   remove them in a dedicated PR (and delete them from the README).
4. **Data-path migration.** On startup, if the `Frek Remote` data directory is missing and the legacy
   `Remoti` one exists, move it (rename, falling back to copy) and log the move; then point
   `identity.rs` at the new paths and drop the `userData` pin in `apps/desktop/electron/main.ts` in
   favour of a one-time settings copy. Ship this *before* or together with the first release that uses
   the new product name, so no install is ever orphaned.
5. **TypeScript internals.** `@remoti/desktop` → `@frek/remote-desktop` (with `package-lock.json`),
   `RemotiBridge` → `FrekBridge`, `window.remoti` → `window.frek`, and the `remoti:*` IPC channels →
   `frek:*` in `main.ts`, `preload.ts` and `bridge.ts` in one commit.
6. **Wire constants and protocol bump.** ALPN, TLS server name, auth context, transcript label, HKDF
   labels (§2.5). Bump `PROTOCOL_VERSION` 2 → 3, ship server and clients together, and keep accepting
   v2 peers for one release if mixed versions must interoperate. This is the only step with real
   blast radius; it is independent of 1-5 and should not ride along with them.
7. **Cosmetic sweep.** Thread and queue names, ObjC class name, test temp-dir prefixes, the `RMTI`
   marker, and the final `README`/doc pass so `grep -ri remoti` returns only historical release notes.
