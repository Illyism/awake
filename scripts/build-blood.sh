#!/usr/bin/env bash
# Builds the native Blood `awake` CLI + watcher daemon and `Awake.app`
# (pure-Blood Metal UI + thin ObjC menu bar shim + sandboxed macOS 26
# AwakeControl.appex WidgetKit extension) into build/ without touching
# /Applications/Awake.app or ~/.local/bin/awake.
set -euo pipefail

export PATH="$HOME/.blood/bin:$PATH"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT/build"
APP_BUNDLE="$OUT_DIR/Awake.app"
CLI_BIN="$OUT_DIR/awake"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/awake-blood-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' HUP INT TERM

if ! command -v blood >/dev/null 2>&1; then
    echo "Error: blood compiler not found in PATH (expected ~/.blood/bin/blood)." >&2
    exit 1
fi

cd "$ROOT"
mkdir -p "$OUT_DIR"

echo "1/5 Checking and linting Blood workspace..."
blood check
blood lint

echo "2/5 Building native Blood awake CLI + watcher daemon..."
BLOOD_CPU=native blood build awake.main --opt 3 --lto thin -o "$CLI_BIN"
chmod 755 "$CLI_BIN"

echo "3/5 Building native Blood Metal Awake.app binary..."
BLOOD_CPU=native blood build awake_app.main --opt 3 --lto thin -o "$WORK/Awake"
chmod 755 "$WORK/Awake"

echo "4/5 Building AppIcon.icns and macOS 26 AwakeControl.appex widget extension..."
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
SRC_SET="$ROOT/control/Assets.xcassets/AppIcon.appiconset"
cp "$SRC_SET/icon_16.png" "$ICONSET/icon_16x16.png"
cp "$SRC_SET/icon_32.png" "$ICONSET/icon_16x16@2x.png"
cp "$SRC_SET/icon_32.png" "$ICONSET/icon_32x32.png"
cp "$SRC_SET/icon_64.png" "$ICONSET/icon_32x32@2x.png"
cp "$SRC_SET/icon_128.png" "$ICONSET/icon_128x128.png"
cp "$SRC_SET/icon_256.png" "$ICONSET/icon_128x128@2x.png"
cp "$SRC_SET/icon_256.png" "$ICONSET/icon_256x256.png"
cp "$SRC_SET/icon_512.png" "$ICONSET/icon_256x256@2x.png"
cp "$SRC_SET/icon_512.png" "$ICONSET/icon_512x512.png"
cp "$SRC_SET/icon_1024.png" "$ICONSET/icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$WORK/AppIcon.icns"

APPEX_PATH=""
SIGN_ID="${AWAKE_SIGN_IDENTITY:-}"
SIGN_TEAM="${AWAKE_TEAM_ID:-}"
USE_RUNTIME=0

if [ -n "$SIGN_ID" ]; then
    USE_RUNTIME=1
else
    SIGN_ID="-"
fi

if xcodebuild -version >/dev/null 2>&1; then
    XCODE_ARGS=(
        -project "$ROOT/control/Awake.xcodeproj"
        -scheme AwakeControl
        -configuration Release
        -destination "platform=macOS,arch=$(uname -m)"
        -derivedDataPath "$WORK/derived"
        -quiet
    )
    if [ "$SIGN_ID" != "-" ] && [ -n "$SIGN_TEAM" ]; then
        XCODE_ARGS+=(
            DEVELOPMENT_TEAM="$SIGN_TEAM"
            CODE_SIGN_IDENTITY="$SIGN_ID"
            OTHER_CODE_SIGN_FLAGS="--timestamp"
            CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
        )
    else
        XCODE_ARGS+=(
            CODE_SIGN_IDENTITY="-"
            DEVELOPMENT_TEAM=""
            AD_HOC_CODE_SIGNING_ALLOWED=YES
        )
    fi
    xcodebuild "${XCODE_ARGS[@]}" build
    APPEX_PATH="$WORK/derived/Build/Products/Release/AwakeControl.appex"
fi

echo "5/5 Assembling and signing build/Awake.app..."
STAGE_APP="$WORK/Awake.app"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources" "$STAGE_APP/Contents/PlugIns"
cp "$ROOT/control/App/Info.plist" "$STAGE_APP/Contents/Info.plist"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"
install -m 755 "$WORK/Awake" "$STAGE_APP/Contents/MacOS/Awake"
install -m 755 "$CLI_BIN" "$STAGE_APP/Contents/Resources/awake"
cp "$WORK/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"

if [ -n "$APPEX_PATH" ] && [ -d "$APPEX_PATH" ]; then
    /usr/bin/ditto "$APPEX_PATH" "$STAGE_APP/Contents/PlugIns/AwakeControl.appex"
fi

xattr -cr "$STAGE_APP"
SIGN_OPTS=(--force --sign "$SIGN_ID")
if [ "$USE_RUNTIME" -eq 1 ]; then
    SIGN_OPTS+=(--options runtime --timestamp)
fi

codesign "${SIGN_OPTS[@]}" "$STAGE_APP/Contents/Resources/awake"
if [ -d "$STAGE_APP/Contents/PlugIns/AwakeControl.appex" ]; then
    codesign "${SIGN_OPTS[@]}" \
        --entitlements "$ROOT/control/Widget/AwakeControl.entitlements" \
        "$STAGE_APP/Contents/PlugIns/AwakeControl.appex"
fi
codesign "${SIGN_OPTS[@]}" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

codesign --force --sign "$SIGN_ID" "$CLI_BIN"

rm -rf "$APP_BUNDLE"
/usr/bin/ditto "$STAGE_APP" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Staged:"
ls -lh "$CLI_BIN"
du -sh "$APP_BUNDLE"
ls -lh "$APP_BUNDLE/Contents/MacOS/Awake" "$APP_BUNDLE/Contents/Resources/awake"
if [ -f "$APP_BUNDLE/Contents/PlugIns/AwakeControl.appex/Contents/MacOS/AwakeControl" ]; then
    ls -lh "$APP_BUNDLE/Contents/PlugIns/AwakeControl.appex/Contents/MacOS/AwakeControl"
fi
