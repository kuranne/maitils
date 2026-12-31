#!/usr/bin/env bash
set -euo pipefail

# Bump version and sha256 in kuranne/homebrew-tap Casks/maitils.rb after a release.
#
# Usage:
#   ./scripts/ci/update-homebrew-tap.sh [release-tag] [sha256sums-path] [tap-repo]
#
# Required env for pushing:
#   HOMEBREW_TAP_TOKEN  GitHub token with contents:write on HOMEBREW_TAP_REPO

RELEASE_TAG="${1:-${RELEASE_TAG:-}}"
SHA256SUMS_PATH="${2:-${SHA256SUMS_PATH:-release-assets/SHA256SUMS.txt}}"
TAP_REPO="${3:-${HOMEBREW_TAP_REPO:-kuranne/homebrew-tap}}"

if [[ -z "${HOMEBREW_TAP_TOKEN:-}" ]]; then
    echo "Skipping Homebrew tap update (HOMEBREW_TAP_TOKEN secret not configured)."
    exit 0
fi

if [[ -z "$RELEASE_TAG" ]]; then
    echo "Error: RELEASE_TAG is required (e.g. v0.9.0)." >&2
    exit 1
fi

if [[ ! -f "$SHA256SUMS_PATH" ]]; then
    echo "Error: SHA256SUMS file not found at $SHA256SUMS_PATH" >&2
    exit 1
fi

VERSION="${RELEASE_TAG#v}"
ARCHIVE_NAME="Maitils-${RELEASE_TAG}-macos-arm64.tar.gz"
SHA256="$(awk -v target="$ARCHIVE_NAME" '$2 == target || $2 == "*"target { print $1; exit }' "$SHA256SUMS_PATH")"

if [[ ! "$SHA256" =~ ^[0-9a-fA-F]{64}$ ]]; then
    echo "Error: Valid 64-hex SHA-256 for '$ARCHIVE_NAME' not found in $SHA256SUMS_PATH" >&2
    exit 1
fi
SHA256="$(printf '%s' "$SHA256" | tr '[:upper:]' '[:lower:]')"

WORK_DIR="$(mktemp -d -t maitils-tap.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

AUTH_HEADER="x-access-token:${HOMEBREW_TAP_TOKEN}"
git clone --depth 1 "https://${AUTH_HEADER}@github.com/${TAP_REPO}.git" "$WORK_DIR/tap"

CASK_PATH="$WORK_DIR/tap/Casks/maitils.rb"
if [[ ! -f "$CASK_PATH" ]]; then
    echo "Error: Cask file not found at $CASK_PATH" >&2
    exit 1
fi

CASK_PATH="$CASK_PATH" NEW_VERSION="$VERSION" NEW_SHA256="$SHA256" python3 - <<'PY'
import os
import re
import sys

path = os.environ["CASK_PATH"]
version = os.environ["NEW_VERSION"]
sha256 = os.environ["NEW_SHA256"]

with open(path, "r", encoding="utf-8") as f:
    text = f.read()

text, ver_count = re.subn(r'(^\s*version\s+)"[^"]+"', rf'\1"{version}"', text, count=1, flags=re.MULTILINE)
text, sha_count = re.subn(r'(^\s*sha256\s+)"[^"]+"', rf'\1"{sha256}"', text, count=1, flags=re.MULTILINE)

if ver_count != 1 or sha_count != 1:
    print(f"Error: Failed to update version/sha256 in {path} (ver={ver_count}, sha={sha_count})", file=sys.stderr)
    sys.exit(1)

with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY

ruby -c "$CASK_PATH"

if git -C "$WORK_DIR/tap" diff --quiet -- Casks/maitils.rb; then
    echo "Homebrew tap already up to date at v${VERSION}."
    exit 0
fi

git -C "$WORK_DIR/tap" config user.name "github-actions[bot]"
git -C "$WORK_DIR/tap" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git -C "$WORK_DIR/tap" add Casks/maitils.rb
git -C "$WORK_DIR/tap" commit -m "chore(cask): bump maitils to v${VERSION}"
git -C "$WORK_DIR/tap" push origin HEAD:main
echo "Updated ${TAP_REPO} Casks/maitils.rb to v${VERSION} (${SHA256:0:12}…)."
