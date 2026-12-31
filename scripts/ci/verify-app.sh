#!/usr/bin/env bash
set -euo pipefail

APP_BUNDLE="${1:-dist/Maitils.app}"
EXECUTABLE="$APP_BUNDLE/Contents/MacOS/Maitils"

if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "Error: App bundle not found at $APP_BUNDLE" >&2
    exit 1
fi

codesign --verify --deep --strict "$APP_BUNDLE"

ENTITLEMENTS="$(codesign -d --entitlements - "$APP_BUNDLE" 2>&1)"
for key in \
    "com.apple.security.cs.disable-library-validation" \
    "com.apple.security.automation.apple-events"; do
    if ! printf '%s\n' "$ENTITLEMENTS" | grep -q "$key"; then
        echo "Error: Missing expected entitlement '$key' in $APP_BUNDLE" >&2
        exit 1
    fi
done

for required in \
    "$APP_BUNDLE/Contents/Resources/Assets.car" \
    "$APP_BUNDLE/Contents/Resources/AppIcon.icns" \
    "$APP_BUNDLE/Contents/Frameworks/libMaitilsBridge.dylib" \
    "dist/plugins/catalog.json"; do
    if [[ ! -f "$required" ]]; then
        echo "Error: Missing required artifact: $required" >&2
        exit 1
    fi
done

if ! otool -L "$EXECUTABLE" | grep -q "@rpath/libMaitilsBridge.dylib"; then
    echo "Error: $EXECUTABLE does not link @rpath/libMaitilsBridge.dylib" >&2
    exit 1
fi

bash scripts/ci/lint-repo.sh
echo "Verified app bundle: $APP_BUNDLE"
