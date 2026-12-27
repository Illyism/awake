#!/usr/bin/env bash
# Builds the native Blood `awake` CLI + watcher daemon and `Awake.app`
# (pure-Blood Metal UI + thin ObjC menu bar/GCD shim + authenticated host-app
# SetAwakeIntent Swift shim + Metadata.appintents + sandboxed macOS 26
# AwakeControl.appex WidgetKit extension) into build/ without touching
# /Applications/Awake.app or ~/.local/bin/awake.
set -euo pipefail

export PATH="$HOME/.blood/bin:$PATH"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT/build"
APP_BUNDLE="$OUT_DIR/Awake.app"
CLI_BIN="$OUT_DIR/awake"
BLOOD_CPU="${BLOOD_CPU:-apple-m1}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/awake-blood-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' HUP INT TERM

if ! command -v blood >/dev/null 2>&1; then
    echo "Error: blood compiler not found in PATH (expected ~/.blood/bin/blood)." >&2
    exit 1
fi

cd "$ROOT"
mkdir -p "$OUT_DIR"

echo "1/6 Checking and linting Blood workspace..."
blood check
blood lint

echo "2/6 Building native Blood awake CLI + watcher daemon (cpu=$BLOOD_CPU)..."
BLOOD_CPU="$BLOOD_CPU" blood build awake.main --opt 3 --lto thin -o "$CLI_BIN"
chmod 755 "$CLI_BIN"

echo "3/6 Building native Blood Metal Awake core library (cpu=$BLOOD_CPU)..."
BLOOD_CPU="$BLOOD_CPU" blood build awake_app --emit cdylib --opt 3 --lto thin -o "$WORK/libAwakeCore.dylib"
chmod 755 "$WORK/libAwakeCore.dylib"
install_name_tool -id "@executable_path/../Frameworks/libAwakeCore.dylib" "$WORK/libAwakeCore.dylib"

echo "4/6 Building host-app SetAwakeIntent shim and Metadata.appintents..."
SDK_ROOT="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTC_BIN="$(xcrun -f swiftc)"
TOOLCHAIN_DIR="$(dirname "$(dirname "$SWIFTC_BIN")")"
APPINTENTS_PROC="$(xcrun -f appintentsmetadataprocessor)"
XCODE_VER="$(xcodebuild -version 2>/dev/null | sed -n 's/^Build version //p' | head -1 || true)"
XCODE_VER="${XCODE_VER:-16A0}"
HOST_ARCH="$(uname -m)"
HOST_TRIPLE="${HOST_ARCH}-apple-macos15.0"

cat >"$WORK/const_extract_protocols.json" <<'EOF'
["AnyResolverProviding","AppEntity","AppEnum","AppExtension","AppIntent","AppIntentsPackage","AppShortcutProviding","AppShortcutsProvider","AppUnionValue","AppUnionValueCasesProviding","DynamicMigration_v1","DynamicOptionsProvider","EntityQuery","ExtensionPointDefining","IntentValueQuery","Resolver","StaticMigration_v1","TransientEntity","_AssistantIntentsProvider","_GenerativeFunctionExtractable","_IntentValueRepresentable"]
EOF

cat >"$WORK/output-file-map.json" <<EOF
{
  "": {
    "object": "$WORK/Awake.o",
    "const-values": "$WORK/Awake.swiftconstvalues"
  }
}
EOF

"$SWIFTC_BIN" \
    -O -whole-module-optimization \
    -module-name Awake \
    -DAWAKE_HOST_APP \
    -swift-version 5 \
    -sdk "$SDK_ROOT" \
    -target "$HOST_TRIPLE" \
    -emit-const-values \
    -const-gather-protocols-list "$WORK/const_extract_protocols.json" \
    -output-file-map "$WORK/output-file-map.json" \
    -c \
    "$ROOT/control/App/HostMain.swift" \
    "$ROOT/control/Shared/SetAwakeIntent.swift"

"$SWIFTC_BIN" \
    -O \
    -module-name Awake \
    -sdk "$SDK_ROOT" \
    -target "$HOST_TRIPLE" \
    "$WORK/Awake.o" \
    -L"$WORK" -lAwakeCore \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -framework AppIntents -framework Foundation \
    -o "$WORK/Awake"
chmod 755 "$WORK/Awake"

printf '%s\n%s\n' \
    "$ROOT/control/App/HostMain.swift" \
    "$ROOT/control/Shared/SetAwakeIntent.swift" \
    >"$WORK/Awake.SwiftFileList"
printf '%s\n' "$WORK/Awake.swiftconstvalues" >"$WORK/Awake.SwiftConstValuesFileList"
: >"$WORK/empty.list"

mkdir -p "$WORK/appintents-out"
"$APPINTENTS_PROC" \
    --toolchain-dir "$TOOLCHAIN_DIR" \
    --module-name Awake \
    --sdk-root "$SDK_ROOT" \
    --xcode-version "$XCODE_VER" \
    --platform-family macOS \
    --deployment-target 15.0 \
    --bundle-identifier com.illyism.awake \
    --output "$WORK/appintents-out" \
    --target-triple "$HOST_TRIPLE" \
    --binary-file "$WORK/Awake" \
    --source-file-list "$WORK/Awake.SwiftFileList" \
    --metadata-file-list "$WORK/empty.list" \
    --static-metadata-file-list "$WORK/empty.list" \
    --swift-const-vals-list "$WORK/Awake.SwiftConstValuesFileList" \
    --compile-time-extraction \
    --deployment-aware-processing \
    --no-app-shortcuts-localization

if [ ! -f "$WORK/appintents-out/Metadata.appintents/extract.actionsdata" ]; then
    echo "Error: failed to generate Metadata.appintents/extract.actionsdata" >&2
    exit 1
fi

echo "5/6 Building AppIcon.icns and macOS 26 AwakeControl.appex widget extension..."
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

echo "6/6 Assembling and signing build/Awake.app..."
STAGE_APP="$WORK/Awake.app"
mkdir -p \
    "$STAGE_APP/Contents/MacOS" \
    "$STAGE_APP/Contents/Frameworks" \
    "$STAGE_APP/Contents/Resources" \
    "$STAGE_APP/Contents/PlugIns"
cp "$ROOT/control/App/Info.plist" "$STAGE_APP/Contents/Info.plist"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"
install -m 755 "$WORK/Awake" "$STAGE_APP/Contents/MacOS/Awake"
install -m 755 "$WORK/libAwakeCore.dylib" "$STAGE_APP/Contents/Frameworks/libAwakeCore.dylib"
install -m 755 "$CLI_BIN" "$STAGE_APP/Contents/Resources/awake"
cp "$WORK/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
/usr/bin/ditto "$WORK/appintents-out/Metadata.appintents" "$STAGE_APP/Contents/Resources/Metadata.appintents"

if [ -n "$APPEX_PATH" ] && [ -d "$APPEX_PATH" ]; then
    /usr/bin/ditto "$APPEX_PATH" "$STAGE_APP/Contents/PlugIns/AwakeControl.appex"
fi

xattr -cr "$STAGE_APP"
SIGN_OPTS=(--force --sign "$SIGN_ID")
if [ "$USE_RUNTIME" -eq 1 ]; then
    SIGN_OPTS+=(--options runtime --timestamp)
fi

codesign "${SIGN_OPTS[@]}" "$STAGE_APP/Contents/Frameworks/libAwakeCore.dylib"
codesign "${SIGN_OPTS[@]}" "$STAGE_APP/Contents/Resources/awake"
if [ -d "$STAGE_APP/Contents/PlugIns/AwakeControl.appex" ]; then
    codesign "${SIGN_OPTS[@]}" \
        --entitlements "$ROOT/control/Widget/AwakeControl.entitlements" \
        "$STAGE_APP/Contents/PlugIns/AwakeControl.appex"
fi
codesign "${SIGN_OPTS[@]}" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

codesign "${SIGN_OPTS[@]}" "$CLI_BIN"

rm -rf "$APP_BUNDLE"
/usr/bin/ditto "$STAGE_APP" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Staged:"
ls -lh "$CLI_BIN"
du -sh "$APP_BUNDLE"
ls -lh \
    "$APP_BUNDLE/Contents/MacOS/Awake" \
    "$APP_BUNDLE/Contents/Frameworks/libAwakeCore.dylib" \
    "$APP_BUNDLE/Contents/Resources/awake" \
    "$APP_BUNDLE/Contents/Resources/Metadata.appintents/extract.actionsdata"
if [ -f "$APP_BUNDLE/Contents/PlugIns/AwakeControl.appex/Contents/MacOS/AwakeControl" ]; then
    ls -lh "$APP_BUNDLE/Contents/PlugIns/AwakeControl.appex/Contents/MacOS/AwakeControl"
fi
