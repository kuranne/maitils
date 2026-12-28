#!/usr/bin/env bash
set -euo pipefail

CONFIG="${1:-release}"
CHANNEL="${2:-prod}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$MACOS_DIR/../.." && pwd)"
APP_NAME="Maitils"
case "$CHANNEL" in
    prod)
        BUNDLE_DISPLAY_NAME="Maitils"
        BUNDLE_ID="local.kuranne.Maitils"
        EXT_APP_NAME="Maitils Extension.app"
        QL_APPEX_BUNDLE_ID="local.kuranne.maitils.quicklook.preview"
        QL_THUMB_BUNDLE_ID="local.kuranne.maitils.quicklook.thumbnail"
        ;;
    dev)
        BUNDLE_DISPLAY_NAME="Maitils Dev"
        BUNDLE_ID="local.kuranne.Maitils.dev"
        EXT_APP_NAME="Maitils Dev Extension.app"
        QL_APPEX_BUNDLE_ID="local.kuranne.maitils.dev.quicklook.preview"
        QL_THUMB_BUNDLE_ID="local.kuranne.maitils.dev.quicklook.thumbnail"
        ;;
    *)
        echo "Error: Unsupported channel '$CHANNEL' (expected 'prod' or 'dev')." >&2
        exit 1
        ;;
esac
APP_BUNDLE="$ROOT_DIR/dist/${BUNDLE_DISPLAY_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
BUNDLE_MACOS_DIR="$CONTENTS_DIR/MacOS"
BUNDLE_FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
BUNDLE_RESOURCES_DIR="$CONTENTS_DIR/Resources"
PLUGINS_DIST_DIR="$ROOT_DIR/dist/plugins"
ICON_BUNDLE="$MACOS_DIR/Resources/AppIcon.icon"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$MACOS_DIR/Resources/Info.plist")"
PLUGIN_API_VERSION="2"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-}"
ARCH="$(uname -m)"

resolve_sign_identity() {
    if [[ -n "${MAITILS_SIGN_IDENTITY:-}" ]]; then
        printf '%s' "$MAITILS_SIGN_IDENTITY"
        return
    fi
    local identity
    identity="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application:/{print $2; exit}')"
    if [[ -z "$identity" ]]; then
        identity="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/{print $2; exit}')"
    fi
    if [[ -n "$identity" ]]; then
        printf '%s' "$identity"
    else
        printf '%s' "-"
    fi
}
SIGN_IDENTITY="$(resolve_sign_identity)"
echo "Using code-signing identity: $SIGN_IDENTITY"

cd "$ROOT_DIR"
cargo build --release -p maitils-ffi -p maitils-plugin-url-hook -p maitils-plugin-music-spotlight -p maitils-plugin-superkey -p maitils-plugin-clipboard -p maitils-plugin-keep-awake -p maitils-plugin-layout-fixer -p maitils-plugin-agent-noti -p maitils-plugin-quicklook -p maitils-plugin-workspace-flow

swift build --package-path "$MACOS_DIR" -c "$CONFIG" --product "$APP_NAME"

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
codesign --force --sign "$SIGN_IDENTITY" "$BUNDLE_FRAMEWORKS_DIR/libMaitilsBridge.dylib"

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
if [[ "$CHANNEL" == "dev" ]]; then
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$CONTENTS_DIR/Info.plist"
    plutil -replace CFBundleName -string "$BUNDLE_DISPLAY_NAME" "$CONTENTS_DIR/Info.plist"
    plutil -replace CFBundleDisplayName -string "$BUNDLE_DISPLAY_NAME" "$CONTENTS_DIR/Info.plist"
    plutil -replace CFBundleURLTypes.0.CFBundleURLSchemes.0 -string "maitils-dev" "$CONTENTS_DIR/Info.plist"
fi
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

for lproj_dir in "$MACOS_DIR"/Resources/*.lproj; do
    if [[ -d "$lproj_dir" ]]; then
        cp -R "$lproj_dir" "$BUNDLE_RESOURCES_DIR/"
    fi
done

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

# Extract AppIntents metadata from SwiftPM's emitted .swiftconstvalues so macOS Spotlight discovers AppShortcuts and snippets.
INTENTS_TMP_DIR="$(mktemp -d -t maitils-appintents.XXXXXX)"
trap 'rm -rf "$INTENTS_TMP_DIR"' EXIT
SDK_ROOT="$(xcrun --show-sdk-path)"
TOOLCHAIN_DIR="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
XCODE_VERSION="$(xcodebuild -version 2>/dev/null | awk '/Build version/ {print $3; exit}')"
if [[ -z "$XCODE_VERSION" ]]; then
    XCODE_VERSION="16A000"
fi
if [[ "$CONFIG" == "release" ]]; then
    SWIFT_CONFIG_DIR="Release"
else
    SWIFT_CONFIG_DIR="Debug"
fi
CONST_SEARCH_DIR="$MACOS_DIR/.build/out/Intermediates.noindex/Maitils.build/${SWIFT_CONFIG_DIR}/Maitils-p.build/Objects-normal/${ARCH}"
SOURCE_LIST_FILE="$INTENTS_TMP_DIR/sources.txt"
CONST_LIST_FILE="$INTENTS_TMP_DIR/const_vals.txt"
find "$MACOS_DIR/Sources/MaitilsApp" -name '*.swift' | sort > "$SOURCE_LIST_FILE"
find "$CONST_SEARCH_DIR" -maxdepth 1 -name '*.swiftconstvalues' | sort > "$CONST_LIST_FILE"
if [[ ! -s "$CONST_LIST_FILE" ]]; then
    echo "Error: No .swiftconstvalues found under $CONST_SEARCH_DIR" >&2
    exit 1
fi
xcrun appintentsmetadataprocessor \
    --output "$BUNDLE_RESOURCES_DIR" \
    --toolchain-dir "$TOOLCHAIN_DIR" \
    --module-name MaitilsApp \
    --sdk-root "$SDK_ROOT" \
    --xcode-version "$XCODE_VERSION" \
    --platform-family macOS \
    --deployment-target 27.0 \
    --target-triple "${ARCH}-apple-macosx27.0" \
    --source-file-list "$SOURCE_LIST_FILE" \
    --swift-const-vals-list "$CONST_LIST_FILE" \
    --no-app-shortcuts-localization
if [[ ! -f "$BUNDLE_RESOURCES_DIR/Metadata.appintents/extract.actionsdata" ]]; then
    echo "Error: Failed to generate Metadata.appintents/extract.actionsdata" >&2
    exit 1
fi
rm -rf "$INTENTS_TMP_DIR"
trap - EXIT

codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

package_rust_plugin() {
    local id="$1"
    local lib_stem="$2"
    local name="$3"
    local category="$4"
    local categories_json="$5"
    local summary="$6"
    local symbol="$7"
    local tint="$8"
    local permissions_json="${9:-[]}"
    local companion_script="${10:-}"
    local companion_app_name="${11:-}"
    local appex_name="${12:-}"
    local appex_bundle_id="${13:-}"
    local appex_config_subdir="${14:-}"
    local extra_appex_name="${15:-}"
    local extra_appex_bundle_id="${16:-}"

    local lib_file="lib${lib_stem}.dylib"
    local built_dylib="$ROOT_DIR/target/release/$lib_file"
    if [[ ! -f "$built_dylib" ]]; then
        echo "Error: Built pure-Rust plugin dylib not found at $built_dylib" >&2
        exit 1
    fi

    local bundle_dir="$PLUGINS_DIST_DIR/${id}.maitilsplugin"
    local contents="$bundle_dir/Contents"
    mkdir -p "$contents/MacOS" "$contents/Resources"

    cp "$built_dylib" "$contents/MacOS/$lib_file"
    chmod +x "$contents/MacOS/$lib_file"
    install_name_tool -id "@loader_path/$lib_file" "$contents/MacOS/$lib_file"

    if otool -L "$contents/MacOS/$lib_file" | grep -q "libswiftCore"; then
        echo "Error: Pure-Rust plugin $lib_file unexpectedly links libswiftCore" >&2
        otool -L "$contents/MacOS/$lib_file" >&2
        exit 1
    fi

    local plugin_version
    plugin_version="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["package"]["version"])' "$ROOT_DIR/plugins/${id}/Cargo.toml")"

    cat > "$contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${lib_file}</string>
    <key>CFBundleIdentifier</key>
    <string>local.kuranne.maitils.plugin.${id}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${name}</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>${plugin_version}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
</dict>
</plist>
EOF

    cat > "$contents/Resources/manifest.toml" <<EOF
id = "${id}"
name = "${name}"
category = "${category}"
categories = ${categories_json}
version = "${plugin_version}"
plugin_api_version = ${PLUGIN_API_VERSION}
summary = "${summary}"
system_image = "${symbol}"
tint = "${tint}"
library = "${lib_file}"
platforms = ["macos"]
EOF

    python3 -c '
import json, sys
for p in json.loads(sys.argv[1]):
    print("\n[[permissions]]")
    print("id = " + json.dumps(p["id"]))
    print("title = " + json.dumps(p["title"]))
    print("reason = " + json.dumps(p["reason"]))
' "$permissions_json" >> "$contents/Resources/manifest.toml"

    if [[ -n "$companion_script" ]]; then
        PLUGIN_VERSION="$plugin_version" MAITILS_SIGN_IDENTITY="$SIGN_IDENTITY" "$companion_script" "$contents/Resources" "$CHANNEL"
        cat >> "$contents/Resources/manifest.toml" <<EOF

[app_extension]
companion_app = "Contents/Resources/${companion_app_name}"
appex_path = "Contents/Resources/${companion_app_name}/Contents/PlugIns/${appex_name}"
bundle_id = "${appex_bundle_id}"
config_mirror_subdir = "${appex_config_subdir}"
EOF
        if [[ -n "$extra_appex_name" && -n "$extra_appex_bundle_id" ]]; then
            cat >> "$contents/Resources/manifest.toml" <<EOF

[[app_extension.extra_extensions]]
appex_path = "Contents/Resources/${companion_app_name}/Contents/PlugIns/${extra_appex_name}"
bundle_id = "${extra_appex_bundle_id}"
EOF
        fi
        # Sign inside-out WITHOUT --deep to preserve sandbox entitlements on the nested .appex.
        codesign --force --sign "$SIGN_IDENTITY" "$contents/MacOS/$lib_file"
        codesign --force --sign "$SIGN_IDENTITY" "$bundle_dir"
    else
        codesign --force --deep --sign "$SIGN_IDENTITY" "$bundle_dir"
    fi

    local archive_name="${id}-${plugin_version}-macos-${ARCH}.tar.gz"
    local archive_path="$PLUGINS_DIST_DIR/$archive_name"
    tar -czf "$archive_path" -C "$PLUGINS_DIST_DIR" "${id}.maitilsplugin"
    rm -rf "$bundle_dir"

    local sha256
    sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
    local download_url="$archive_name"
    if [[ -n "$RELEASE_BASE_URL" ]]; then
        download_url="${RELEASE_BASE_URL%/}/${archive_name}"
    fi

    PLUGIN_RECORDS+=("$(python3 -c 'import json,sys; target=f"macos-{sys.argv[13]}"; artifact={"download_url":sys.argv[10],"sha256":sys.argv[11]}; print(json.dumps({"id":sys.argv[1],"name":sys.argv[2],"category":sys.argv[3],"categories":json.loads(sys.argv[4]),"version":sys.argv[5],"plugin_api_version":int(sys.argv[6]),"summary":sys.argv[7],"system_image":sys.argv[8],"tint":sys.argv[9],"download_url":sys.argv[10],"sha256":sys.argv[11],"platforms":["macos"],"targets":{target:artifact},"permissions":json.loads(sys.argv[12])}))' \
        "$id" "$name" "$category" "$categories_json" "$plugin_version" "$PLUGIN_API_VERSION" "$summary" "$symbol" "$tint" "$download_url" "$sha256" "$permissions_json" "$ARCH")")
}

PLUGIN_RECORDS=()
package_rust_plugin \
    "url-hook" \
    "maitils_plugin_url_hook" \
    "URL Hook" \
    "Automation" \
    '["Automation", "Media", "Productivity"]' \
    "Rule-based WHEN/IF/THEN-ELSE URL automation triggered by media, app lifecycle, Workspace Flow, and power events." \
    "link.badge.plus" \
    "orange" \
    '[{"id":"media_remote","title":"Media Playback Events (Lazy)","reason":"Starts MediaRemoteAdapter only when an enabled rule uses Media triggers or conditions."},{"id":"automation","title":"Browser Tab URLs (Optional)","reason":"Reads the active browser tab domain lazily only when a triggered rule uses a Browser Domain condition."}]'

package_rust_plugin \
    "music-spotlight" \
    "maitils_plugin_music_spotlight" \
    "Music Spotlight" \
    "Media" \
    '["Media", "Spotlight"]' \
    "Shows live Spotify Now Playing, recent tracks, and interactive playback controls directly in macOS Spotlight (no OAuth)." \
    "magnifyingglass.circle" \
    "green" \
    '[{"id":"automation","title":"Music Player Automation","reason":"Reads current track metadata and runs playback commands via Apple Events when the target player is running (no OAuth or API keys)."}]'

package_rust_plugin \
    "superkey" \
    "maitils_plugin_superkey" \
    "Super Key" \
    "Input" \
    '["Input", "Productivity"]' \
    "Turns a single key (Right Option by default) into a Super modifier chord when held, or Escape when tapped." \
    "command" \
    "indigo" \
    '[{"id":"accessibility","title":"Accessibility (Input Monitoring)","reason":"Intercepts the configured trigger key via CGEventTap to emit Super modifier chords or tap actions."}]'

package_rust_plugin \
    "clipboard" \
    "maitils_plugin_clipboard" \
    "Clipboard" \
    "Input" \
    '["Input", "Productivity"]' \
    "Maccy-style searchable history with FIFO/LIFO sequential paste and Command-hold reordering." \
    "doc.on.clipboard" \
    "cyan" \
    '[{"id":"accessibility","title":"Accessibility (Auto-Paste)","reason":"Synthesizes ⌘V into the previously active app when pasting from clipboard history or sequential queue."},{"id":"clipboard","title":"Clipboard History","reason":"Monitors system pasteboard changes to record text, images, and file references locally."}]'

package_rust_plugin \
    "keep-awake" \
    "maitils_plugin_keep_awake" \
    "Keep Awake" \
    "System" \
    '["System", "Power"]' \
    "Prevents your Mac from sleeping indefinitely or for a timed duration using native power assertions." \
    "cup.and.saucer" \
    "green" \
    '[{"id":"power_assertion","title":"Prevent System Sleep","reason":"Creates a macOS IOPMAssertion to keep your Mac awake until turned off or the timer expires."}]'

package_rust_plugin \
    "layout-fixer" \
    "maitils_plugin_layout_fixer" \
    "Layout Typo Fixer" \
    "Input" \
    '["Input", "Productivity"]' \
    "Converts text typed in the wrong keyboard layout (e.g. l;ylfu ↔ สวัสดี) and optionally switches the input source." \
    "character.cursor.ibeam" \
    "teal" \
    '[{"id":"accessibility","title":"Accessibility (Copy & Paste)","reason":"Captures selected text with ⌘C and replaces it with converted text via ⌘V when you press the shortcut."}]'

package_rust_plugin \
    "agent-noti" \
    "maitils_plugin_agent_noti" \
    "Agent Noti" \
    "AI" \
    '["AI", "Developer"]' \
    "Floating token usage HUD (Ring or Notch Box) and Liquid Glass + sound completion pings for local AI agents." \
    "bell.badge.waveform" \
    "purple" \
    '[{"id":"local_files","title":"Local Session Logs & Feed","reason":"Incrementally reads local Antigravity / Claude Code / Codex JSONL logs and ~/.cache/maitils/agent-noti.json (no API keys or network calls)."}]'

package_rust_plugin \
    "quicklook" \
    "maitils_plugin_quicklook" \
    "Quick Look" \
    "Utilities" \
    '["Utilities"]' \
    "Preview Markdown, source code, JSON, config files, archives (ZIP/RAR/TAR/ZST), and folders in Finder." \
    "eye" \
    "blue" \
    '[{"id":"quicklook_extension","title":"macOS Quick Look Extension","reason":"Registers the sandboxed read-only Maitils Extension with macOS Finder via pluginkit. Enable once in System Settings → Login Items & Extensions → Quick Look."}]' \
    "$SCRIPT_DIR/build-quicklook-appex.sh" \
    "$EXT_APP_NAME" \
    "MaitilsQuickLook.appex" \
    "$QL_APPEX_BUNDLE_ID" \
    "MaitilsQuickLook" \
    "MaitilsQuickLookThumbnail.appex" \
    "$QL_THUMB_BUNDLE_ID"

package_rust_plugin \
    "workspace-flow" \
    "maitils_plugin_workspace_flow" \
    "Workspace Flow" \
    "Productivity" \
    '["Productivity", "Automation", "System"]' \
    "Switch native macOS Dock profiles and Bunch-style TOML workspaces via hotkeys, floating switcher, Spotlight, or URL schemes." \
    "rectangle.3.group" \
    "blue" \
    '[{"id":"automation","title":"Dock & Workspace Automation","reason":"Reads and updates native macOS Dock layout preferences, toggles appearance/desktop settings, launches or gently quits apps, and runs your configured workspace hooks."}]'

python3 -c 'import json,sys; print(json.dumps({"plugin_api_version":int(sys.argv[1]),"plugins":[json.loads(x) for x in sys.argv[2:]]}, indent=2))' \
    "$PLUGIN_API_VERSION" "${PLUGIN_RECORDS[@]}" > "$PLUGINS_DIST_DIR/catalog.json"

echo "Built $APP_BUNDLE and pure-Rust plugins catalog at $PLUGINS_DIST_DIR/catalog.json"
