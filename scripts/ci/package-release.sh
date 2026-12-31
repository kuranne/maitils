#!/usr/bin/env bash
set -euo pipefail

RELEASE_TAG="${1:-${RELEASE_TAG:-}}"
GITHUB_REPOSITORY="${2:-${GITHUB_REPOSITORY:-}}"
OUT_DIR="${3:-release-assets}"
PLUGIN_API_VERSION="5"
EXPECTED_PLUGINS="16"

if [[ -z "$RELEASE_TAG" || -z "$GITHUB_REPOSITORY" ]]; then
    echo "Usage: $0 <release-tag> <owner/repo> [output-dir]" >&2
    exit 1
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

DMG_PATH="$OUT_DIR/Maitils-${RELEASE_TAG}-macos-arm64.dmg"
TAR_PATH="$OUT_DIR/Maitils-${RELEASE_TAG}-macos-arm64.tar.gz"

bash platforms/macos/scripts/package-dmg.sh dist/Maitils.app "$DMG_PATH" "Maitils"

# Notarizing the DMG notarizes the enclosed Maitils.app in a single round-trip.
if [[ "${MAITILS_HARDENED_RUNTIME:-0}" == "1" \
    && -n "${APPLE_NOTARY_KEY_BASE64:-}" \
    && -n "${APPLE_NOTARY_KEY_ID:-}" \
    && -n "${APPLE_NOTARY_ISSUER_ID:-}" ]]; then
    TMP_DIR="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
    KEY_PATH="$TMP_DIR/AuthKey_${APPLE_NOTARY_KEY_ID}.p8"
    printf '%s' "$APPLE_NOTARY_KEY_BASE64" | base64 --decode > "$KEY_PATH"
    if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf 'MAITILS_TEMP_NOTARY_KEY=%s\n' "$KEY_PATH" >> "$GITHUB_ENV"
    fi
    xcrun notarytool submit "$DMG_PATH" \
        --key "$KEY_PATH" \
        --key-id "$APPLE_NOTARY_KEY_ID" \
        --issuer "$APPLE_NOTARY_ISSUER_ID" \
        --wait
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler staple dist/Maitils.app
    echo "Notarized and stapled $DMG_PATH and dist/Maitils.app."
else
    echo "Skipping notarization (notary secrets or Developer ID signing not configured)."
fi

tar -czf "$TAR_PATH" -C dist Maitils.app
cp dist/plugins/catalog.json dist/plugins/kuranne--*-macos-arm64.tar.gz "$OUT_DIR/"

EXPECTED_PREFIX="https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}/" \
EXPECTED_API_VERSION="$PLUGIN_API_VERSION" \
EXPECTED_PLUGINS="$EXPECTED_PLUGINS" \
CATALOG_PATH="$OUT_DIR/catalog.json" \
python3 - <<'PY'
import json
import os

with open(os.environ["CATALOG_PATH"], encoding="utf-8") as f:
    cat = json.load(f)

expected_api = int(os.environ["EXPECTED_API_VERSION"])
expected_plugins = int(os.environ["EXPECTED_PLUGINS"])
prefix = os.environ["EXPECTED_PREFIX"]

assert cat["plugin_api_version"] == expected_api, (
    f"Unexpected API version: {cat['plugin_api_version']} (expected {expected_api})"
)
plugins = cat["plugins"]
assert len(plugins) == expected_plugins, (
    f"Expected {expected_plugins} plugins, got {len(plugins)}"
)
for plugin in plugins:
    url = plugin["download_url"]
    assert url.startswith(prefix), f"Bad download_url for {plugin['id']}: {url}"

print(f"Verified catalog.json: ABI v{cat['plugin_api_version']}, {len(plugins)} plugins.")
PY

(cd "$OUT_DIR" && shasum -a 256 \
    "Maitils-${RELEASE_TAG}-macos-arm64.dmg" \
    "Maitils-${RELEASE_TAG}-macos-arm64.tar.gz" \
    catalog.json \
    kuranne--*-macos-arm64.tar.gz > SHA256SUMS.txt)

COUNT="$(ls -1 "$OUT_DIR" | wc -l | tr -d ' ')"
echo "Staged $COUNT release asset(s):"
ls -lh "$OUT_DIR"
