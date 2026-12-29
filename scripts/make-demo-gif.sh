#!/usr/bin/env bash
set -euo pipefail

# Convert a macOS screen recording (.mov/.mp4) into a crisp, GitHub-friendly GIF
# using 2-pass ffmpeg palette generation.
#
# Usage:
#   ./scripts/make-demo-gif.sh <input.mov> <output.gif> [width=900] [fps=15] [max_colors=256]
#
# Example:
#   ./scripts/make-demo-gif.sh ~/Desktop/demo.mov assets/demos/quicklook.gif 900 15 256

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <input.mov> <output.gif> [width=900] [fps=15] [max_colors=256]" >&2
    exit 1
fi

INPUT="$1"
OUTPUT="$2"
WIDTH="${3:-900}"
FPS="${4:-15}"
MAX_COLORS="${5:-256}"

if ! command -v ffmpeg >/dev/null 2>&1; then
    echo "Error: ffmpeg is required (install via 'brew install ffmpeg')." >&2
    exit 1
fi

mkdir -p "$(dirname "$OUTPUT")"

TMPDIR_WORK="$(mktemp -d)"
PALETTE="${TMPDIR_WORK}/palette.png"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

FILTERS="fps=${FPS},scale=${WIDTH}:-1:flags=lanczos,format=rgb24"

ffmpeg -y -v error -i "$INPUT" \
    -vf "${FILTERS},palettegen=max_colors=${MAX_COLORS}:stats_mode=diff" \
    -frames:v 1 -update 1 \
    "$PALETTE"

ffmpeg -y -v error -i "$INPUT" -i "$PALETTE" \
    -lavfi "${FILTERS}[x];[x][1:v]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle" \
    -loop 0 \
    "$OUTPUT"

SIZE_HUMAN="$(du -h "$OUTPUT" | awk '{print $1}')"
echo "Generated ${OUTPUT} (${SIZE_HUMAN}, width=${WIDTH}px, fps=${FPS}, colors=${MAX_COLORS})"
