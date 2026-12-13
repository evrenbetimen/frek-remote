#!/usr/bin/env bash
# Builds the distributable macOS release: "Frek Remote.app" plus a .dmg.
#
#   apps/frek_app/tool/package_macos.sh                       # version from pubspec.yaml
#   apps/frek_app/tool/package_macos.sh --version 0.2.0       # stamp a version
#   apps/frek_app/tool/package_macos.sh --out /tmp/dist       # choose the output dir
#
# What it does, in order: build the Rust agent in release, let Xcode embed and
# sign it into the .app, ad-hoc sign the bundle (there is no Developer ID on
# this machine), verify bundle id / version / icon / agent, then wrap the app
# in a compressed disk image with an /Applications shortcut.
#
# Prerequisites: Xcode with the macOS SDK (CLT alone cannot run `flutter build
# macos`), Flutter on PATH, cargo on PATH. See RELEASE.md.
set -euo pipefail

cd "$(dirname "$0")/.."
APP_DIR="$PWD"
REPO_ROOT="$(cd ../.. && pwd)"
cd "$REPO_ROOT"

PRODUCT="Frek Remote"
BUNDLE_ID="org.frek.remote"
MIN_MACOS="12.0"
VERSION=""
BUILD_NUMBER=""
OUT_DIR="$REPO_ROOT/dist"
MAKE_DMG=1
SKIP_AGENT=0

usage() {
  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:-}"; shift 2 ;;
    --build-number) BUILD_NUMBER="${2:-}"; shift 2 ;;
    --out) OUT_DIR="${2:-}"; shift 2 ;;
    --no-dmg) MAKE_DMG=0; shift ;;
    --skip-agent) SKIP_AGENT=1; shift ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- preflight ---------------------------------------------------------------

step "preflight"
for tool in flutter cargo xcrun hdiutil shasum; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is not on PATH"
done
xcodebuild -version >/dev/null 2>&1 ||
  fail "xcodebuild is unavailable (Command Line Tools only); use apps/frek_app/tool/build_macos_clt.sh for a debug bundle"

avail_gib=$(df -g "$REPO_ROOT" | awk 'NR==2 {print $4}')
[ "${avail_gib:-0}" -ge 8 ] || fail "only ${avail_gib} GiB free; a release build needs ~8 GiB"

if [ -z "$VERSION" ]; then
  VERSION=$(sed -n 's/^version: \([^+]*\).*/\1/p' "$APP_DIR/pubspec.yaml" | head -1)
  [ -n "$VERSION" ] || fail "could not read the version from apps/frek_app/pubspec.yaml"
fi
if [ -z "$BUILD_NUMBER" ]; then
  BUILD_NUMBER=$(sed -n 's/^version: [^+]*+\([0-9]*\).*/\1/p' "$APP_DIR/pubspec.yaml" | head -1)
  [ -n "$BUILD_NUMBER" ] || BUILD_NUMBER=1
fi
printf '    version %s (%s), macOS %s+\n' "$VERSION" "$BUILD_NUMBER" "$MIN_MACOS"

# --- agent -------------------------------------------------------------------

AGENT="$REPO_ROOT/target/release/remoti-agent"
if [ "$SKIP_AGENT" = "1" ] && [ -x "$AGENT" ]; then
  step "agent (reusing $AGENT)"
else
  step "agent (cargo build --release)"
  cargo build --release --locked -p remoti-core --bin remoti-agent
fi
[ -x "$AGENT" ] || fail "the agent was not built at $AGENT"
# The Xcode "Bundle Agent" phase copies exactly this binary and fails a release
# build when it is missing.
export FREK_AGENT_BIN="$AGENT"

# --- Flutter app -------------------------------------------------------------

step "flutter build macos --release"
( cd "$APP_DIR" && flutter pub get )
( cd "$APP_DIR" && flutter build macos --release \
    --build-name "$VERSION" --build-number "$BUILD_NUMBER" )

APP="$APP_DIR/build/macos/Build/Products/Release/$PRODUCT.app"
[ -d "$APP" ] || fail "no app at $APP"

# --- verify ------------------------------------------------------------------

step "verify"
plist="$APP/Contents/Info.plist"
read_setting() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null; }

got_id=$(read_setting CFBundleIdentifier)
[ "$got_id" = "$BUNDLE_ID" ] || fail "bundle id is '$got_id', expected $BUNDLE_ID"

got_version=$(read_setting CFBundleShortVersionString)
[ "$got_version" = "$VERSION" ] || fail "bundle version is '$got_version', expected $VERSION"

got_build=$(read_setting CFBundleVersion)
[ "$got_build" = "$BUILD_NUMBER" ] || fail "bundle build number is '$got_build', expected $BUILD_NUMBER"

icon_name=$(read_setting CFBundleIconFile)
icon="$APP/Contents/Resources/$icon_name.icns"
[ -n "$icon_name" ] && [ -f "$icon" ] || fail "bundle icon '$icon_name.icns' is missing from Contents/Resources"
printf '    icon %s (%s, %s bytes)\n' "$icon_name.icns" "$(shasum -a 256 "$icon" | cut -c1-12)" "$(stat -f%z "$icon")"

EMBEDDED_AGENT="$APP/Contents/Resources/bin/remoti-agent"
[ -x "$EMBEDDED_AGENT" ] || fail "the agent is not embedded at Contents/Resources/bin/remoti-agent"
agent_version=$("$EMBEDDED_AGENT" --version 2>/dev/null | awk '{print $2}')
[ -n "$agent_version" ] || fail "the embedded agent does not answer --version"
printf '    agent %s (%s bytes)\n' "$agent_version" "$(stat -f%z "$EMBEDDED_AGENT")"

# --- ad-hoc signature --------------------------------------------------------

# A Developer ID (when one exists) replaces the ad-hoc signature here; see
# RELEASE.md. Ad-hoc deliberately skips the hardened runtime, which only pays
# off for notarization.
IDENTITY="${FREK_SIGN_IDENTITY:--}"
ENTITLEMENTS="$APP_DIR/macos/Runner/Release.entitlements"
sign_flags=(--force)
if [ "$IDENTITY" = "-" ]; then
  step "sign (ad-hoc)"
  sign_flags+=(--sign -)
else
  step "sign ($IDENTITY)"
  sign_flags+=(--sign "$IDENTITY" --options runtime --timestamp)
fi
for nested in "$APP/Contents/Frameworks/"*.framework "$EMBEDDED_AGENT"; do
  codesign "${sign_flags[@]}" "$nested"
done
codesign "${sign_flags[@]}" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'

# ARCHS ---------------------------------------------------------------
# The app and the bundled agent must agree on architecture: cargo builds for
# the host, so a universal app would carry a single-arch agent.
app_archs=$(lipo -archs "$APP/Contents/MacOS/$PRODUCT")
agent_archs=$(lipo -archs "$EMBEDDED_AGENT")
printf '    app %s, agent %s\n' "$app_archs" "$agent_archs"
for arch in $agent_archs; do
  case " $app_archs " in
    *" $arch "*) ;;
    *) fail "the app is $app_archs but the agent is $agent_archs; build the agent for every app arch (lipo)" ;;
  esac
done


if [ "$IDENTITY" = "-" ]; then
  printf '\nThe bundle is ad-hoc signed and NOT notarized: on another Mac the first launch needs '
  printf 'right-click → Open, or xattr -d com.apple.quarantine. See RELEASE.md.\n'
fi

# --- dmg ---------------------------------------------------------------------

VERSIONED="Frek-Remote-$VERSION"
mkdir -p "$OUT_DIR"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/frek-dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT

step "assemble $VERSIONED.dmg"
ditto "$APP" "$STAGE/$PRODUCT.app"
ln -s /Applications "$STAGE/Applications"
DMG="$OUT_DIR/$VERSIONED.dmg"
hdiutil create -quiet -volname "$PRODUCT" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
shasum -a 256 "$DMG" | awk '{print $1}' > "$DMG.sha256"

app_size=$(du -sh "$APP" | awk '{print $1}')
dmg_size=$(stat -f%z "$DMG")
printf '\n    app  %s (%s)\n' "$app_size" "$APP"
printf '    dmg  %.1f MiB  %s\n' "$(echo "$dmg_size" | awk '{print $1/1048576}')" "$DMG"
printf '    sha256 %s\n' "$(cat "$DMG.sha256")"
