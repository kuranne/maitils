#!/usr/bin/env bash
set -euo pipefail

CONFIG="${1:-release}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$MACOS_DIR/../.." && pwd)"
APP_NAME="Maitils"
APP_BUNDLE="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
BUNDLE_MACOS_DIR="$CONTENTS_DIR/MacOS"
BUNDLE_RESOURCES_DIR="$CONTENTS_DIR/Resources"
ICON_BUNDLE="$MACOS_DIR/Resources/AppIcon.icon"

cd "$ROOT_DIR"
cargo build --release -p maitils-ffi

swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product "$APP_NAME"
BIN_PATH="$(swift build --package-path "$MACOS_DIR" -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_PATH/$APP_NAME"

if [[ ! -f "$EXECUTABLE" ]]; then
    echo "Error: Built executable not found at $EXECUTABLE" >&2
    exit 1
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$BUNDLE_MACOS_DIR" "$BUNDLE_RESOURCES_DIR"

cp "$EXECUTABLE" "$BUNDLE_MACOS_DIR/$APP_NAME"
chmod +x "$BUNDLE_MACOS_DIR/$APP_NAME"
cp "$MACOS_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

if [[ -d "$ICON_BUNDLE" ]]; then
    PARTIAL_PLIST="$(mktemp -t maitils-actool-plist.XXXXXX)"
    trap 'rm -f "$PARTIAL_PLIST"' EXIT
    xcrun actool \
        --compile "$BUNDLE_RESOURCES_DIR" \
        --app-icon AppIcon \
        --minimum-deployment-target 14.0 \
        --platform macosx \
        --enable-on-demand-resources NO \
        --output-partial-info-plist "$PARTIAL_PLIST" \
        "$ICON_BUNDLE" >/dev/null
    rm -f "$PARTIAL_PLIST"
    trap - EXIT
fi

codesign --force --deep --sign - "$APP_BUNDLE"

echo "Built $APP_BUNDLE"
