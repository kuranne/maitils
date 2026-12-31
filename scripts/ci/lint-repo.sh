#!/usr/bin/env bash
set -euo pipefail

# Lint shell syntax across macOS and CI scripts.
for script in platforms/macos/scripts/*.sh scripts/ci/*.sh; do
    if [[ -f "$script" ]]; then
        bash -n "$script"
    fi
done

# Validate macOS XML property lists.
python3 - <<'PY'
import plistlib

for path in (
    "platforms/macos/Resources/Info.plist",
    "platforms/macos/Resources/Maitils.entitlements",
):
    with open(path, "rb") as f:
        plistlib.load(f)
PY

# Enforce single-window host UI rules (no MenuBarExtra / LSUIElement).
if grep -rnE --exclude-dir=.build --exclude-dir=target "MenuBarExtra|LSUIElement" core platforms; then
    echo "Error: MenuBarExtra or LSUIElement is forbidden in Maitils." >&2
    exit 1
fi

echo "Repository lint checks passed."
