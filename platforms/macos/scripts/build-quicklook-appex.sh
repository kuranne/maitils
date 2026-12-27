#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIR="${1:-}"
if [[ -z "$OUTPUT_DIR" ]]; then
    echo "Usage: $0 <output-dir>" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$MACOS_DIR/../.." && pwd)"
EXT_SRC_DIR="$MACOS_DIR/QuickLookExtension"
STATIC_LIB="$ROOT_DIR/target/release/libmaitils_plugin_quicklook.a"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$MACOS_DIR/Resources/Info.plist")"

if [[ ! -f "$STATIC_LIB" ]]; then
    echo "Error: Built staticlib not found at $STATIC_LIB" >&2
    exit 1
fi

SDK_PATH="$(xcrun --show-sdk-path)"
ARCH="$(uname -m)"
HOST_APP="$OUTPUT_DIR/Maitils Quick Look.app"
HOST_CONTENTS="$HOST_APP/Contents"
APPEX_BUNDLE="$HOST_CONTENTS/PlugIns/MaitilsQuickLook.appex"
APPEX_CONTENTS="$APPEX_BUNDLE/Contents"
ICON_BUNDLE="$MACOS_DIR/Resources/AppIcon.icon"

rm -rf "$HOST_APP"
mkdir -p "$HOST_CONTENTS/MacOS" "$HOST_CONTENTS/Resources" "$APPEX_CONTENTS/MacOS"

swiftc \
    -O \
    -sdk "$SDK_PATH" \
    -target "${ARCH}-apple-macosx27.0" \
    -application-extension \
    -module-name MaitilsQuickLook \
    -import-objc-header "$EXT_SRC_DIR/QuickLookFFI.h" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework QuickLookUI \
    -framework UniformTypeIdentifiers \
    -framework Foundation \
    "$EXT_SRC_DIR/PreviewProvider.swift" \
    "$STATIC_LIB" \
    -o "$APPEX_CONTENTS/MacOS/MaitilsQuickLook"

cp "$EXT_SRC_DIR/AppexInfo.plist" "$APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$APP_VERSION" "$APPEX_CONTENTS/Info.plist"

swiftc \
    -O \
    -sdk "$SDK_PATH" \
    -target "${ARCH}-apple-macosx27.0" \
    "$EXT_SRC_DIR/HostAppMain.swift" \
    -o "$HOST_CONTENTS/MacOS/MaitilsQuickLookHost"

cp "$EXT_SRC_DIR/HostAppInfo.plist" "$HOST_CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$APP_VERSION" "$HOST_CONTENTS/Info.plist"
printf 'APPL????' > "$HOST_CONTENTS/PkgInfo"

if [[ -d "$ICON_BUNDLE" ]]; then
    PARTIAL_PLIST="$(mktemp -t maitils-ql-actool-plist.XXXXXX)"
    trap 'rm -f "$PARTIAL_PLIST"' EXIT
    xcrun actool \
        --compile "$HOST_CONTENTS/Resources" \
        --app-icon AppIcon \
        --minimum-deployment-target 27.0 \
        --platform macosx \
        --enable-on-demand-resources NO \
        --output-partial-info-plist "$PARTIAL_PLIST" \
        "$ICON_BUNDLE" >/dev/null
    rm -f "$PARTIAL_PLIST"
    trap - EXIT
fi

# Sign inside-out WITHOUT --deep so sandbox entitlements on the .appex remain intact.
codesign --force --entitlements "$EXT_SRC_DIR/MaitilsQuickLook.entitlements" --sign - "$APPEX_BUNDLE"
codesign --force --sign - "$HOST_APP"

echo "Built companion Quick Look host app at $HOST_APP"
