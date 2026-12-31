#!/usr/bin/env bash
set -euo pipefail

HEAD_REF="${1:-${HEAD_REF:-}}"

if [[ "$HEAD_REF" != "release" && "$HEAD_REF" != release/* ]]; then
    echo "Error: Pull requests into 'main' must originate from 'release' or 'release/*' (got '$HEAD_REF')." >&2
    exit 1
fi

echo "Verified promotion branch: $HEAD_REF -> main"
