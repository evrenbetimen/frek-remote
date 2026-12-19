# Releasing Frek Remote for macOS

Frek Remote ships as one artifact: **`Frek-Remote-<version>.dmg`**, a compressed
disk image holding `Frek Remote.app` and a shortcut to `/Applications`. The app
carries the Rust agent inside it, so nothing else has to be installed.

```
Frek Remote.app/Contents
├── MacOS/Frek Remote                 the Flutter shell
├── Frameworks/App.framework          Dart code + assets
├── Frameworks/FlutterMacOS.framework Flutter embedder
├── Frameworks/frek_video.framework   VideoToolbox decode plugin
├── Resources/bin/remoti-agent        the Rust agent the shell supervises
├── Resources/AppIcon.icns            the green Frek mark
└── Info.plist                        org.frek.remote, version, permission strings
```

## Prerequisites

| Need | Why |
| --- | --- |
| Xcode with the macOS SDK (`xcodebuild`) | `flutter build macos` runs inside `xcodebuild`; the Command Line Tools alone cannot |
| Flutter 3.38.x on `PATH` | `subosito/flutter-action` pins 3.38.5 in CI |
| Rust 1.85+ with `cargo` | builds `remoti-agent` |
| ~8 GiB free disk, ~10 minutes | LTO release profile |

On a machine with only the CLT there is no release path — use
`apps/frek_app/tool/build_macos_clt.sh debug` for a runnable debug bundle.

## Cutting a release locally

```bash
cd apps/frek_app
./tool/package_macos.sh                # version and build number from pubspec.yaml
./tool/package_macos.sh --version 0.2.0 --build-number 12
```

It writes `dist/Frek-Remote-<version>.dmg` and `dist/Frek-Remote-<version>.dmg.sha256`
and prints both sizes. Steps, in order:

1. `cargo build --release --locked -p remoti-core --bin remoti-agent`.
2. `flutter build macos --release --build-name <version> --build-number <n>`; the
   Xcode **Bundle Agent** build phase copies the agent into `Contents/Resources/bin`
   and signs it. A release build **fails** if the agent binary is missing, so the
   image can never ship without it (set `FREK_AGENT_BIN` to point the phase at a
   different binary, e.g. a shared `CARGO_TARGET_DIR`).
3. Verify: bundle id `org.frek.remote`, `CFBundleShortVersionString`,
   `CFBundleVersion`, the icon named by `CFBundleIconFile`, the embedded agent
   answering `--version`, and that app and agent have the same architecture.
4. Sign ad-hoc (`codesign -s -`) and verify with `--deep --strict`.
5. Build the dmg with `hdiutil` and write its SHA-256.

Bump the version in `apps/frek_app/pubspec.yaml` (`version: 0.1.0+1` — the part
after `+` is `CFBundleVersion`) or pass `--version` / `--build-number`, which
stamp the build without touching the working tree.

## Cutting a release from CI

`.github/workflows/release-macos.yml` runs the same script on `macos-latest`:

* **Tag** — `git tag -a v0.2.0 -m "Frek Remote 0.2.0" && git push origin v0.2.0`
  builds 0.2.0, uploads the workflow artifact `frek-remote-macos-v0.2.0`, and
  attaches the dmg and its `.sha256` to a **draft** GitHub release with a body
  that explains the Gatekeeper step. Publish it with
  `gh release edit v0.2.0 --draft=false` once the download has been tried.
* **Manual** — Actions → *Release (macOS app)* → *Run workflow* with a version.
  Artifact only; no release is created.

The workflow is written but has **not been executed on GitHub yet** (this
organization has no Capy credits and the branch was never pushed), so the first
tagged run is the proof: the local script it calls is verified, the runner setup
(Flutter action pin, Rust cache, Xcode preinstalled on `macos-latest`) is not.

## Signing: ad-hoc, not notarized

There is no Apple Developer ID certificate for frek.org yet, so the bundle is
signed ad-hoc (`codesign --sign -`). Apple gatekeeping consequences:

* A **downloaded** dmg is quarantined. The first launch fails with
  *"Apple could not verify 'Frek Remote' is free of malware"* (macOS 15+) or
  *"Frek Remote cannot be opened because the developer cannot be verified"*.
* The person must either:
  * right-click (or Control-click) **Frek Remote** → **Open** → **Open**, once; or
  * `xattr -d com.apple.quarantine "/Applications/Frek Remote.app"`; or
  * System Settings → Privacy & Security → **Open Anyway**.
* Checking locally: `codesign -dv --verbose=4 "Frek Remote.app"` shows
  `Signature=adhoc`; `spctl -a -vv "Frek Remote.app"` rejects it (`source=no usable signature`).
  That is expected, not a broken build.

What ad-hoc signing *does* give: Apple Silicon refuses to run unsigned code, so
the bundle must be signed to launch at all; the entitlements in
`apps/frek_app/macos/Runner/Release.entitlements` (no sandbox, network
client/server, library validation off) survive the ad-hoc signature, and
macOS TCC prompts — Screen Recording, Accessibility — work normally.

### The Developer ID seam

Two marked places, nothing else changes:

1. `apps/frek_app/tool/package_macos.sh` — export a signing identity
   (`FREK_SIGN_IDENTITY="Developer ID Application: frek.org (TEAMID)"`) and the
   script signs with `--options runtime` and that identity instead of `-`.
2. `.github/workflows/release-macos.yml` — the step **"Sign with Developer ID and
   notarize (not configured)"** (`if: false`) is the slot for:

   ```bash
   security create-keychain -p "$MACOS_KEYCHAIN_PWD" build.keychain
   security import certificate.p12 -k build.keychain -P "$MACOS_CERTIFICATE_PWD" -T /usr/bin/codesign
   security set-key-partition-list -S apple-tool:,apple: -k "$MACOS_KEYCHAIN_PWD" build.keychain
   security default-keychain -s build.keychain

   FREK_SIGN_IDENTITY="Developer ID Application: frek.org (TEAMID)" \
     apps/frek_app/tool/package_macos.sh --version "${VERSION#v}"

   xcrun notarytool submit dist/Frek-Remote-*.dmg \
     --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait
   xcrun stapler staple dist/Frek-Remote-*.dmg
   ```

   With a Developer ID, `--options runtime` (hardened runtime) must stay on; it
   is deliberately not applied to the ad-hoc build.

## Supported systems

* **macOS 12.0 or newer** (`LSMinimumSystemVersion` = `MACOSX_DEPLOYMENT_TARGET` = 12.0).
* **Apple Silicon.** `cargo` builds the agent for the host, so the dmg is built
  for the build machine's architecture; a universal build needs
  `rustup target add x86_64-apple-darwin` plus `lipo` over both agent builds, and
  is out of scope for 0.1.

## What the app asks the person for

All three are System Settings → Privacy & Security entries, granted per binary —
the binary is `Frek Remote.app/Contents/Resources/bin/remoti-agent`, so a
permission granted to a development build does not carry over to the installed app.

| Permission | Asked when | Needed for |
| --- | --- | --- |
| **Screen Recording** | first *Erişime aç* (host), or at *İzinleri iste* | capturing the screen that is shared |
| **Accessibility** | same prompt (the agent raises it via `AXIsProcessTrustedWithOptions`) | applying the viewer's mouse and keyboard |
| **Screen & System Audio Recording** | same TCC row on macOS 15+ | sharing system audio (ScreenCaptureKit audio rides the screen-capture permission; no microphone prompt) |

Nothing else is requested: no files, no contacts, no automation of other apps.
After granting, the app picks the permission up on the next event without a restart.

## Before you publish a build

* The default signaling server is `signal.frek.org`, which **has no DNS record
  yet**. A fresh install cannot reach it until a server answers at that name —
  see [docs/signaling-deploy.md](docs/signaling-deploy.md) for deploying one. Tell
  testers to set a reachable server in the app's server dialog until then (a local
  `remoti-signaling` works: run it with `--listen 127.0.0.1:18080` and use
  `ws://127.0.0.1:18080/ws`).
* There is no auto-update; a new release replaces `/Applications/Frek Remote.app`.

## Troubleshooting

* **The Dock still shows an old icon** (the Flutter logo, say) after replacing a
  build: macOS caches app icons per bundle path. `touch "/Applications/Frek Remote.app"`
  then `killall Dock`, or move the bundle to a new path. The icon inside the
  bundle is the source of truth — `sips -s format png "Frek Remote.app/Contents/Resources/AppIcon.icns" --out /tmp/icon.png`.
* **`flutter build macos` fails at the Bundle Agent phase** with
  `error: …/target/release/remoti-agent is missing`: build the agent first, or
  use `tool/package_macos.sh`, which does it in the right order.
* **The app launches but shows "Ajan durdu"**: the embedded agent could not start.
  Run it by hand to see why:
  `"Frek Remote.app/Contents/Resources/bin/remoti-agent" --log-format text ipc`.
