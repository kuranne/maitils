#!/usr/bin/env bash
set -euo pipefail

APP_BUNDLE="${1:-}"
OUTPUT_DMG="${2:-}"
VOLUME_NAME="${3:-Maitils}"

if [[ -z "$APP_BUNDLE" || -z "$OUTPUT_DMG" ]]; then
    echo "Usage: $0 <app-bundle-path> <output-dmg-path> [volume-name]" >&2
    exit 1
fi

if [[ ! -d "$APP_BUNDLE" || "$APP_BUNDLE" != *.app ]]; then
    echo "Error: App bundle not found or does not end with .app: $APP_BUNDLE" >&2
    exit 1
fi

APP_NAME="$(basename "$APP_BUNDLE")"
OUTPUT_DIR="$(dirname "$OUTPUT_DMG")"
mkdir -p "$OUTPUT_DIR"

STAGE_DIR="$(mktemp -d -t maitils-dmg.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT

# Copy with ditto so symlinks, extended attributes, and code signatures remain intact.
ditto "$APP_BUNDLE" "$STAGE_DIR/$APP_NAME"
ln -s /Applications "$STAGE_DIR/Applications"

rm -f "$OUTPUT_DMG"
/usr/bin/hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$OUTPUT_DMG"

SIGN_IDENTITY="${MAITILS_SIGN_IDENTITY:-}"
if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
    if [[ -n "${MAITILS_HARDENED_RUNTIME:-}" ]]; then
        HARDENED_RUNTIME="$MAITILS_HARDENED_RUNTIME"
    elif [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
        HARDENED_RUNTIME="1"
    else
        HARDENED_RUNTIME="0"
    fi
    if [[ "$HARDENED_RUNTIME" == "1" ]]; then
        codesign --force --timestamp --sign "$SIGN_IDENTITY" "$OUTPUT_DMG"
    else
        codesign --force --sign "$SIGN_IDENTITY" "$OUTPUT_DMG"
    fi
fi

/usr/bin/hdiutil verify "$OUTPUT_DMG"
echo "Packaged DMG at $OUTPUT_DMG"
