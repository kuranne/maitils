#!/usr/bin/env bash
set -euo pipefail

OUTPUT_DIR="${1:-}"
CHANNEL="${2:-prod}"
if [[ -z "$OUTPUT_DIR" ]]; then
    echo "Usage: $0 <output-dir> [prod|dev]" >&2
    exit 1
fi

case "$CHANNEL" in
    prod)
        HOST_DISPLAY_NAME="Maitils Extension"
        HOST_BUNDLE_ID="local.kuranne.maitils.extension.host"
        APPEX_BUNDLE_ID="local.kuranne.maitils.quicklook.preview"
        THUMB_APPEX_BUNDLE_ID="local.kuranne.maitils.quicklook.thumbnail"
        ;;
    dev)
        HOST_DISPLAY_NAME="Maitils Dev Extension"
        HOST_BUNDLE_ID="local.kuranne.maitils.dev.extension.host"
        APPEX_BUNDLE_ID="local.kuranne.maitils.dev.quicklook.preview"
        THUMB_APPEX_BUNDLE_ID="local.kuranne.maitils.dev.quicklook.thumbnail"
        ;;
    *)
        echo "Error: Unsupported channel '$CHANNEL' (expected 'prod' or 'dev')." >&2
        exit 1
        ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$MACOS_DIR/../.." && pwd)"
EXT_SRC_DIR="$MACOS_DIR/QuickLookExtension"
STATIC_LIB="$ROOT_DIR/target/release/libmaitils_plugin_quicklook.a"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$MACOS_DIR/Resources/Info.plist")"
EXT_VERSION="${PLUGIN_VERSION:-$APP_VERSION}"

if [[ ! -f "$STATIC_LIB" ]]; then
    echo "Error: Built staticlib not found at $STATIC_LIB" >&2
    exit 1
fi

SDK_PATH="$(xcrun --show-sdk-path)"
ARCH="$(uname -m)"
HOST_APP="$OUTPUT_DIR/${HOST_DISPLAY_NAME}.app"
HOST_CONTENTS="$HOST_APP/Contents"
APPEX_BUNDLE="$HOST_CONTENTS/PlugIns/MaitilsQuickLook.appex"
APPEX_CONTENTS="$APPEX_BUNDLE/Contents"
THUMB_APPEX_BUNDLE="$HOST_CONTENTS/PlugIns/MaitilsQuickLookThumbnail.appex"
THUMB_APPEX_CONTENTS="$THUMB_APPEX_BUNDLE/Contents"
ICON_BUNDLE="$MACOS_DIR/Resources/AppIcon.icon"

rm -rf "$HOST_APP"
mkdir -p "$HOST_CONTENTS/MacOS" "$HOST_CONTENTS/Resources" "$APPEX_CONTENTS/MacOS" "$THUMB_APPEX_CONTENTS/MacOS"

# 1. Quick Look Preview extension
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
plutil -replace CFBundleShortVersionString -string "$EXT_VERSION" "$APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier -string "$APPEX_BUNDLE_ID" "$APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleDisplayName -string "Quick Look Preview" "$APPEX_CONTENTS/Info.plist"

# 2. Quick Look Thumbnail extension (grouped with Preview under the same host app in System Settings)
swiftc \
    -O \
    -sdk "$SDK_PATH" \
    -target "${ARCH}-apple-macosx27.0" \
    -application-extension \
    -module-name MaitilsQuickLookThumbnail \
    -import-objc-header "$EXT_SRC_DIR/QuickLookFFI.h" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework QuickLookThumbnailing \
    -framework AppKit \
    -framework CoreGraphics \
    -framework Foundation \
    "$EXT_SRC_DIR/ThumbnailProvider.swift" \
    "$STATIC_LIB" \
    -o "$THUMB_APPEX_CONTENTS/MacOS/MaitilsQuickLookThumbnail"

cp "$EXT_SRC_DIR/ThumbnailAppexInfo.plist" "$THUMB_APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$EXT_VERSION" "$THUMB_APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier -string "$THUMB_APPEX_BUNDLE_ID" "$THUMB_APPEX_CONTENTS/Info.plist"
plutil -replace CFBundleDisplayName -string "Quick Look Thumbnail" "$THUMB_APPEX_CONTENTS/Info.plist"

# 3. Companion host executable
swiftc \
    -O \
    -sdk "$SDK_PATH" \
    -target "${ARCH}-apple-macosx27.0" \
    "$EXT_SRC_DIR/HostAppMain.swift" \
    -o "$HOST_CONTENTS/MacOS/MaitilsExtension"

cp "$EXT_SRC_DIR/HostAppInfo.plist" "$HOST_CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$EXT_VERSION" "$HOST_CONTENTS/Info.plist"
plutil -replace CFBundleIdentifier -string "$HOST_BUNDLE_ID" "$HOST_CONTENTS/Info.plist"
plutil -replace CFBundleName -string "$HOST_DISPLAY_NAME" "$HOST_CONTENTS/Info.plist"
plutil -replace CFBundleDisplayName -string "$HOST_DISPLAY_NAME" "$HOST_CONTENTS/Info.plist"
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

# Sign inside-out WITHOUT --deep so sandbox entitlements on both .appex bundles remain intact.
SIGN_IDENTITY="${MAITILS_SIGN_IDENTITY:--}"
if [[ -n "${MAITILS_HARDENED_RUNTIME:-}" ]]; then
    HARDENED_RUNTIME="$MAITILS_HARDENED_RUNTIME"
elif [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
    HARDENED_RUNTIME="1"
else
    HARDENED_RUNTIME="0"
fi

codesign_with_mode() {
    if [[ "$HARDENED_RUNTIME" == "1" && "$SIGN_IDENTITY" != "-" ]]; then
        codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"
    else
        codesign --force --sign "$SIGN_IDENTITY" "$@"
    fi
}

codesign_with_mode --entitlements "$EXT_SRC_DIR/MaitilsQuickLook.entitlements" "$APPEX_BUNDLE"
codesign_with_mode --entitlements "$EXT_SRC_DIR/MaitilsQuickLook.entitlements" "$THUMB_APPEX_BUNDLE"
codesign_with_mode "$HOST_APP"

echo "Built companion extension host app at $HOST_APP"
