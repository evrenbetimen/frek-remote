#!/usr/bin/env bash
# Builds "Frek Remote.app" without Xcode.
#
# Flutter's macOS build normally runs inside `xcodebuild`. On a machine that has
# only the Command Line Tools (`xcodebuild`/`ibtool` are absent, which is the
# case on this MacBook), this script does the same three steps by hand:
#
#   1. `flutter assemble` produces App.framework (Dart code + assets) and copies
#      FlutterMacOS.framework from the engine artifacts.
#   2. `swiftc` compiles the programmatic runner in macos/clt_runner/.
#   3. The bundle is assembled, given an Icon, and ad-hoc signed.
#
# Usage: tool/build_macos_clt.sh [debug|release]
#   debug   (default) JIT engine, fastest to build, what `flutter run` would use
#   release AOT snapshot, smaller/quick, no debug service
#
# With a full Xcode install, `flutter build macos` is the supported path and
# this script is unnecessary.
set -euo pipefail

cd "$(dirname "$0")/.."
APP_DIR="$PWD"
MODE="${1:-debug}"
case "$MODE" in
  debug) CONFIG=Debug ;;
  release) CONFIG=Release ;;
  *)
    echo "usage: $0 [debug|release]" >&2
    exit 2
    ;;
esac

FLUTTER_BIN="$(command -v flutter)" || {
  echo "flutter is not on PATH" >&2
  exit 1
}
FLUTTER_ROOT="$(cd "$(dirname "$FLUTTER_BIN")/.." && pwd)"
SDK_ROOT="$(xcrun --sdk macosx --show-sdk-path)"
OUT="$APP_DIR/build/macos-clt/$CONFIG"
APP="$OUT/Frek Remote.app"
CONTENTS="$APP/Contents"
SWIFT_TARGET="arm64-apple-macos12.0"

echo "==> flutter assemble ($MODE)"
rm -rf "$OUT"
mkdir -p "$OUT"
"$FLUTTER_BIN" assemble \
  --no-version-check \
  --output="$OUT/" \
  -dTargetPlatform=darwin \
  -dTargetFile=lib/main.dart \
  -dBuildMode="$MODE" \
  -dConfiguration="$CONFIG" \
  -dDarwinArchs=arm64 \
  -dSdkRoot="$SDK_ROOT" \
  -dSplitDebugInfo= \
  -dTreeShakeIcons=true \
  -dTrackWidgetCreation=true \
  -dDartObfuscation= \
  -dAction=build \
  -dFrontendServerStarterPath= \
  --ExtraGenSnapshotOptions= \
  --DartDefines= \
  --ExtraFrontEndOptions= \
  -dSrcRoot="$APP_DIR/macos" \
  "${MODE}_unpack_macos" "${MODE}_macos_bundle_flutter_assets"

echo "==> bundle"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources/bin" "$CONTENTS/Frameworks"
cp -R "$OUT/App.framework" "$CONTENTS/Frameworks/"
cp -R "$OUT/FlutterMacOS.framework" "$CONTENTS/Frameworks/"
cp ../../assets/branding/tauri/icon.icns "$CONTENTS/Resources/frek.icns"

# Ship the agent next to the app: the shell supervises it as a child process.
AGENT_BIN="../../target/release/remoti-agent"
if [ -x "$AGENT_BIN" ]; then
  cp "$AGENT_BIN" "$CONTENTS/Resources/bin/remoti-agent"
else
  echo "warning: $AGENT_BIN missing; run 'cargo build --release -p remoti-core --bin remoti-agent'" >&2
fi

sed \
  -e "s|\$(DEVELOPMENT_LANGUAGE)|en|g" \
  -e "s|\$(EXECUTABLE_NAME)|frek_app|g" \
  -e "s|\$(PRODUCT_NAME)|Frek Remote|g" \
  -e "s|\$(PRODUCT_BUNDLE_IDENTIFIER)|org.frek.remote|g" \
  -e "s|\$(FLUTTER_BUILD_NAME)|0.1.0|g" \
  -e "s|\$(FLUTTER_BUILD_NUMBER)|1|g" \
  -e "s|\$(MACOSX_DEPLOYMENT_TARGET)|12.0|g" \
  -e "s|\$(PRODUCT_COPYRIGHT)|Copyright © 2026 frek.org|g" \
  macos/Runner/Info.plist >"$CONTENTS/Info.plist"

# macOS permission strings, matching the Electron build so the TCC prompts read
# the same in both shells.
/usr/libexec/PlistBuddy -c "Set :CFBundleIconFile frek" "$CONTENTS/Info.plist" >/dev/null
/usr/libexec/PlistBuddy -c \
  "Add :NSScreenCaptureUsageDescription string Frek Remote, bu bilgisayarın ekranını bağlanan kişiye paylaşmak için ekran kaydına erişir." \
  "$CONTENTS/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c \
  "Add :NSAppleEventsUsageDescription string Frek Remote, uzak oturumda fare ve klavye kontrolü için erişilebilirlik izni kullanır." \
  "$CONTENTS/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :NSHighResolutionCapable bool true" "$CONTENTS/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 12.0" "$CONTENTS/Info.plist" >/dev/null 2>&1 || true

echo "==> compile runner"
swiftc -O -target "$SWIFT_TARGET" -sdk "$SDK_ROOT" \
  -F "$CONTENTS/Frameworks" -framework FlutterMacOS \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -o "$CONTENTS/MacOS/frek_app" \
  macos/clt_runner/main.swift \
  macos/Flutter/GeneratedPluginRegistrant.swift

echo "==> sign (ad-hoc)"
codesign --force --sign - "$CONTENTS/Frameworks/FlutterMacOS.framework"
codesign --force --sign - "$CONTENTS/Frameworks/App.framework"
if [ -f "$CONTENTS/Resources/bin/remoti-agent" ]; then
  codesign --force --sign - "$CONTENTS/Resources/bin/remoti-agent"
fi
codesign --force --sign - --entitlements macos/clt_runner/clt.entitlements "$APP"

echo "==> built: $APP"
echo "    (Xcode builds go to build/macos/Build/Products/$CONFIG; this path stays separate so the two never overwrite each other)"
