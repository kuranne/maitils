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
BUNDLE_FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
BUNDLE_RESOURCES_DIR="$CONTENTS_DIR/Resources"
PLUGINS_DIST_DIR="$ROOT_DIR/dist/plugins"
ICON_BUNDLE="$MACOS_DIR/Resources/AppIcon.icon"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$MACOS_DIR/Resources/Info.plist")"
PLUGIN_API_VERSION="1"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-}"
ARCH="$(uname -m)"

cd "$ROOT_DIR"
cargo build --release -p maitils-ffi

swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product "$APP_NAME"
swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product MusicActionPlugin
swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product SuperKeyPlugin
swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product ClipboardPlugin

BIN_PATH="$(swift build --package-path "$MACOS_DIR" -c "$CONFIG" --show-bin-path)"
EXECUTABLE="$BIN_PATH/$APP_NAME"
BRIDGE_DYLIB="$BIN_PATH/libMaitilsBridge.dylib"

if [[ ! -f "$EXECUTABLE" ]]; then
    echo "Error: Built executable not found at $EXECUTABLE" >&2
    exit 1
fi
if [[ ! -f "$BRIDGE_DYLIB" ]]; then
    echo "Error: Built dynamic bridge not found at $BRIDGE_DYLIB" >&2
    exit 1
fi

rewrite_bridge_ref() {
    local target="$1"
    local ref
    ref="$(otool -L "$target" | awk '/libMaitilsBridge\.dylib/ {print $1; exit}')"
    if [[ -n "$ref" && "$ref" != "@rpath/libMaitilsBridge.dylib" ]]; then
        install_name_tool -change "$ref" "@rpath/libMaitilsBridge.dylib" "$target"
    fi
}

ensure_rpath() {
    local target="$1"
    local rpath="$2"
    if ! otool -l "$target" | grep -q "path $rpath "; then
        install_name_tool -add_rpath "$rpath" "$target"
    fi
}

rm -rf "$APP_BUNDLE" "$PLUGINS_DIST_DIR"
mkdir -p "$BUNDLE_MACOS_DIR" "$BUNDLE_FRAMEWORKS_DIR" "$BUNDLE_RESOURCES_DIR" "$PLUGINS_DIST_DIR"

cp "$BRIDGE_DYLIB" "$BUNDLE_FRAMEWORKS_DIR/libMaitilsBridge.dylib"
install_name_tool -id "@rpath/libMaitilsBridge.dylib" "$BUNDLE_FRAMEWORKS_DIR/libMaitilsBridge.dylib"
codesign --force --sign - "$BUNDLE_FRAMEWORKS_DIR/libMaitilsBridge.dylib"

cp "$EXECUTABLE" "$BUNDLE_MACOS_DIR/$APP_NAME"
chmod +x "$BUNDLE_MACOS_DIR/$APP_NAME"
rewrite_bridge_ref "$BUNDLE_MACOS_DIR/$APP_NAME"
ensure_rpath "$BUNDLE_MACOS_DIR/$APP_NAME" "@executable_path/../Frameworks"
if ! otool -L "$BUNDLE_MACOS_DIR/$APP_NAME" | grep -q "@rpath/libMaitilsBridge.dylib"; then
    echo "Error: $APP_NAME does not dynamically link @rpath/libMaitilsBridge.dylib" >&2
    otool -L "$BUNDLE_MACOS_DIR/$APP_NAME" >&2
    exit 1
fi

cp "$MACOS_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

if [[ -d "$ICON_BUNDLE" ]]; then
    PARTIAL_PLIST="$(mktemp -t maitils-actool-plist.XXXXXX)"
    trap 'rm -f "$PARTIAL_PLIST"' EXIT
    xcrun actool \
        --compile "$BUNDLE_RESOURCES_DIR" \
        --app-icon AppIcon \
        --minimum-deployment-target 27.0 \
        --platform macosx \
        --enable-on-demand-resources NO \
        --output-partial-info-plist "$PARTIAL_PLIST" \
        "$ICON_BUNDLE" >/dev/null
    rm -f "$PARTIAL_PLIST"
    trap - EXIT
fi

codesign --force --deep --sign - "$APP_BUNDLE"

package_plugin() {
    local id="$1"
    local product="$2"
    local name="$3"
    local category="$4"
    local summary="$5"
    local symbol="$6"
    local tint="$7"
    local principal="$8"
    local permissions_json="${9:-[]}"

    local dylib="$BIN_PATH/lib${product}.dylib"
    if [[ ! -f "$dylib" ]]; then
        echo "Error: Built plugin dylib not found at $dylib" >&2
        exit 1
    fi

    local bundle_dir="$PLUGINS_DIST_DIR/${id}.maitilsplugin"
    local contents="$bundle_dir/Contents"
    mkdir -p "$contents/MacOS" "$contents/Resources"

    cp "$dylib" "$contents/MacOS/$product"
    chmod +x "$contents/MacOS/$product"
    install_name_tool -id "@loader_path/$product" "$contents/MacOS/$product"
    rewrite_bridge_ref "$contents/MacOS/$product"
    ensure_rpath "$contents/MacOS/$product" "@executable_path/../Frameworks"
    if ! otool -L "$contents/MacOS/$product" | grep -q "@rpath/libMaitilsBridge.dylib"; then
        echo "Error: $product does not dynamically link @rpath/libMaitilsBridge.dylib" >&2
        otool -L "$contents/MacOS/$product" >&2
        exit 1
    fi

    cat > "$contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${product}</string>
    <key>CFBundleIdentifier</key>
    <string>local.kuranne.maitils.plugin.${id}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${name}</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>NSPrincipalClass</key>
    <string>${principal}</string>
</dict>
</plist>
EOF

    cat > "$contents/Resources/manifest.toml" <<EOF
id = "${id}"
name = "${name}"
category = "${category}"
version = "${APP_VERSION}"
plugin_api_version = ${PLUGIN_API_VERSION}
summary = "${summary}"
system_image = "${symbol}"
tint = "${tint}"
principal_class = "${principal}"
EOF

    python3 -c '
import json, sys
for p in json.loads(sys.argv[1]):
    print("\n[[permissions]]")
    print("id = " + json.dumps(p["id"]))
    print("title = " + json.dumps(p["title"]))
    print("reason = " + json.dumps(p["reason"]))
' "$permissions_json" >> "$contents/Resources/manifest.toml"

    codesign --force --deep --sign - "$bundle_dir"

    local archive_name="${id}-${APP_VERSION}-macos-${ARCH}.tar.gz"
    local archive_path="$PLUGINS_DIST_DIR/$archive_name"
    tar -czf "$archive_path" -C "$PLUGINS_DIST_DIR" "${id}.maitilsplugin"
    rm -rf "$bundle_dir"

    local sha256
    sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
    local download_url="$archive_name"
    if [[ -n "$RELEASE_BASE_URL" ]]; then
        download_url="${RELEASE_BASE_URL%/}/${archive_name}"
    fi

    PLUGIN_RECORDS+=("$(python3 -c 'import json,sys; print(json.dumps({"id":sys.argv[1],"name":sys.argv[2],"category":sys.argv[3],"version":sys.argv[4],"plugin_api_version":int(sys.argv[5]),"summary":sys.argv[6],"system_image":sys.argv[7],"tint":sys.argv[8],"download_url":sys.argv[9],"sha256":sys.argv[10],"permissions":json.loads(sys.argv[11])}))' \
        "$id" "$name" "$category" "$APP_VERSION" "$PLUGIN_API_VERSION" "$summary" "$symbol" "$tint" "$download_url" "$sha256" "$permissions_json")")
}

PLUGIN_RECORDS=()
package_plugin \
    "music-action" \
    "MusicActionPlugin" \
    "Music Action" \
    "Media & Automation" \
    "Runs configurable links when whitelisted media apps or browser tabs play or pause." \
    "music.note" \
    "orange" \
    "MusicActionPluginEntry" \
    '[{"id":"media_remote","title":"Media Playback Events","reason":"Reads currently playing app and playback state via MediaRemoteAdapter to trigger configured links."},{"id":"automation","title":"Browser Tab URLs (Optional)","reason":"Reads the active browser tab domain only when a browser is added to your website whitelist."}]'

package_plugin \
    "superkey" \
    "SuperKeyPlugin" \
    "Super Key" \
    "Input & Productivity" \
    "Turns a single key (Right Option by default) into a Super modifier chord when held, or Escape when tapped." \
    "command" \
    "indigo" \
    "SuperKeyPluginEntry" \
    '[{"id":"accessibility","title":"Accessibility (Input Monitoring)","reason":"Intercepts the configured trigger key via CGEventTap to emit Super modifier chords or tap actions."}]'

package_plugin \
    "clipboard" \
    "ClipboardPlugin" \
    "Clipboard" \
    "Input & Productivity" \
    "Maccy-style searchable history with FIFO/LIFO sequential paste and Command-hold reordering." \
    "doc.on.clipboard" \
    "cyan" \
    "ClipboardPluginEntry" \
    '[{"id":"accessibility","title":"Accessibility (Auto-Paste)","reason":"Synthesizes ⌘V into the previously active app when pasting from clipboard history or sequential queue."},{"id":"clipboard","title":"Clipboard History","reason":"Monitors system pasteboard changes to record text, images, and file references locally."}]'

python3 -c 'import json,sys; print(json.dumps({"plugin_api_version":int(sys.argv[1]),"plugins":[json.loads(x) for x in sys.argv[2:]]}, indent=2))' \
    "$PLUGIN_API_VERSION" "${PLUGIN_RECORDS[@]}" > "$PLUGINS_DIST_DIR/catalog.json"

echo "Built $APP_BUNDLE and plugins catalog at $PLUGINS_DIST_DIR/catalog.json"
