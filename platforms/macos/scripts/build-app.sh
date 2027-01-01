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
HOST_ENTITLEMENTS="$MACOS_DIR/Resources/Maitils.entitlements"
APP_VERSION="$(plutil -extract CFBundleShortVersionString raw "$MACOS_DIR/Resources/Info.plist")"
PLUGIN_API_VERSION="5"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-}"
ARCH="$(uname -m)"

resolve_sign_info() {
    if [[ -n "${MAITILS_SIGN_IDENTITY:-}" ]]; then
        SIGN_IDENTITY="$MAITILS_SIGN_IDENTITY"
        if [[ -n "${MAITILS_HARDENED_RUNTIME:-}" ]]; then
            HARDENED_RUNTIME="$MAITILS_HARDENED_RUNTIME"
        elif [[ "$SIGN_IDENTITY" == "Developer ID Application:"* ]]; then
            HARDENED_RUNTIME="1"
        else
            HARDENED_RUNTIME="0"
        fi
        return
    fi
    local dev_id
    dev_id="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application:/{print $2; exit}')"
    if [[ -n "$dev_id" ]]; then
        SIGN_IDENTITY="$dev_id"
        HARDENED_RUNTIME="${MAITILS_HARDENED_RUNTIME:-1}"
        return
    fi
    local apple_dev
    apple_dev="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/{print $2; exit}')"
    if [[ -n "$apple_dev" ]]; then
        SIGN_IDENTITY="$apple_dev"
        HARDENED_RUNTIME="${MAITILS_HARDENED_RUNTIME:-0}"
        return
    fi
    local local_cert_name="${MAITILS_LOCAL_CERT_NAME:-Maitils Signing}"
    local local_id
    local_id="$(security find-identity -v -p codesigning 2>/dev/null | awk -v name="\"${local_cert_name}\"" 'index($0, name) > 0 {print $2; exit}')"
    if [[ -n "$local_id" ]]; then
        SIGN_IDENTITY="$local_id"
        HARDENED_RUNTIME="${MAITILS_HARDENED_RUNTIME:-0}"
        return
    fi
    SIGN_IDENTITY="-"
    HARDENED_RUNTIME="${MAITILS_HARDENED_RUNTIME:-0}"
}

codesign_with_mode() {
    if [[ "$HARDENED_RUNTIME" == "1" && "$SIGN_IDENTITY" != "-" ]]; then
        codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"
    else
        codesign --force --sign "$SIGN_IDENTITY" "$@"
    fi
}

resolve_sign_info
echo "Using code-signing identity: $SIGN_IDENTITY (hardened runtime: $HARDENED_RUNTIME)"

cd "$ROOT_DIR"
cargo build --release -p maitils-ffi -p maitils-plugin-app-uninstaller -p maitils-plugin-automation -p maitils-plugin-audio-router -p maitils-plugin-command-palette -p maitils-plugin-drop-shelf -p maitils-plugin-menu-action -p maitils-plugin-menu-bar -p maitils-plugin-superkey -p maitils-plugin-clipboard -p maitils-plugin-keep-awake -p maitils-plugin-layout-fixer -p maitils-plugin-agent-noti -p maitils-plugin-quicklook -p maitils-plugin-screen-ocr -p maitils-plugin-window-layout -p maitils-plugin-workspace-flow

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
codesign_with_mode "$BUNDLE_FRAMEWORKS_DIR/libMaitilsBridge.dylib"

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

codesign_with_mode "$BUNDLE_MACOS_DIR/$APP_NAME"
codesign_with_mode --entitlements "$HOST_ENTITLEMENTS" "$APP_BUNDLE"

package_rust_plugin() {
    local crate_dir="$1"
    local lib_stem="$2"
    local companion_script="${3:-}"
    local companion_app_name="${4:-}"
    local appex_name="${5:-}"
    local appex_bundle_id="${6:-}"
    local appex_config_subdir="${7:-}"
    local extra_appex_name="${8:-}"
    local extra_appex_bundle_id="${9:-}"

    local lib_file="lib${lib_stem}.dylib"
    local built_dylib="$ROOT_DIR/target/release/$lib_file"
    if [[ ! -f "$built_dylib" ]]; then
        echo "Error: Built pure-Rust plugin dylib not found at $built_dylib" >&2
        exit 1
    fi

    if otool -L "$built_dylib" | grep -q "libswiftCore"; then
        echo "Error: Pure-Rust plugin $lib_file unexpectedly links libswiftCore" >&2
        otool -L "$built_dylib" >&2
        exit 1
    fi

    local manifest_json
    manifest_json="$(python3 -c '
import ctypes, json, sys

class MaitilsOwnedBuffer(ctypes.Structure):
    _fields_ = [
        ("ptr", ctypes.c_void_p),
        ("len", ctypes.c_size_t),
        ("free_fn", ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p)),
        ("alloc_ctx", ctypes.c_void_p),
    ]

class MaitilsPluginFactoryV1(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("get_manifest_json", ctypes.CFUNCTYPE(MaitilsOwnedBuffer)),
        ("create_plugin", ctypes.c_void_p),
    ]

class MaitilsPluginEntry(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("abi_major", ctypes.c_uint32),
        ("abi_minor", ctypes.c_uint32),
        ("get_factory", ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p)),
    ]

lib = ctypes.CDLL(sys.argv[1])
lib.maitils_plugin_entry.argtypes = []
lib.maitils_plugin_entry.restype = ctypes.POINTER(MaitilsPluginEntry)
entry_ptr = lib.maitils_plugin_entry()
if not entry_ptr:
    raise RuntimeError("maitils_plugin_entry returned NULL")
entry = entry_ptr.contents
expected_ver = int(sys.argv[2])
if entry.abi_major != expected_ver:
    raise RuntimeError(f"Expected ABI major {expected_ver}, got {entry.abi_major}")
factory_ptr = entry.get_factory(b"maitils.plugin.factory/1")
if not factory_ptr:
    raise RuntimeError("Plugin missing maitils.plugin.factory/1")
factory = ctypes.cast(factory_ptr, ctypes.POINTER(MaitilsPluginFactoryV1)).contents
buf = factory.get_manifest_json()
if not buf.ptr or buf.len == 0:
    raise RuntimeError("get_manifest_json returned empty buffer")
try:
    raw = ctypes.string_at(buf.ptr, buf.len).decode("utf-8")
finally:
    if buf.free_fn:
        buf.free_fn(buf.ptr, buf.len, buf.alloc_ctx)
data = json.loads(raw)
api_ver = data.get("plugin_api_version")
if api_ver != expected_ver:
    raise RuntimeError(f"Expected plugin_api_version {expected_ver}, got {api_ver}")
print(json.dumps(data))
' "$built_dylib" "$PLUGIN_API_VERSION")"

    local id author plugin_name name plugin_version
    id="$(printf '%s' "$manifest_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
    author="${id%%/*}"
    plugin_name="${id#*/}"
    if [[ -z "$author" || -z "$plugin_name" || "$author" == "$id" ]]; then
        echo "Error: Plugin id '$id' from $lib_file must be scoped as <author>/<plugin>" >&2
        exit 1
    fi
    name="$(printf '%s' "$manifest_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
    plugin_version="$(printf '%s' "$manifest_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"

    local cargo_version
    cargo_version="$(python3 -c 'import sys, tomllib; print(tomllib.load(open(sys.argv[1], "rb"))["package"]["version"])' "$ROOT_DIR/plugins/${crate_dir}/Cargo.toml")"
    if [[ "$plugin_version" != "$cargo_version" ]]; then
        echo "Error: Plugin '$id' manifest version ($plugin_version) != Cargo.toml ($cargo_version)" >&2
        exit 1
    fi

    local bundle_dir="$PLUGINS_DIST_DIR/${plugin_name}.maitilsplugin"
    local contents="$bundle_dir/Contents"
    mkdir -p "$contents/MacOS" "$contents/Resources"

    cp "$built_dylib" "$contents/MacOS/$lib_file"
    chmod +x "$contents/MacOS/$lib_file"
    install_name_tool -id "@loader_path/$lib_file" "$contents/MacOS/$lib_file"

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
    <string>local.kuranne.maitils.plugin.${author}.${plugin_name}</string>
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

    printf '%s' "$manifest_json" | python3 -c '
import json, sys, tomllib

data = json.load(sys.stdin)
data["library"] = sys.argv[1]
if not data.get("platforms"):
    data["platforms"] = ["macos"]
data.pop("app_extension", None)

def strip_none(v):
    if isinstance(v, dict):
        return {k: strip_none(val) for k, val in v.items() if val is not None}
    if isinstance(v, list):
        return [strip_none(x) for x in v if x is not None]
    return v

def toml_key(k):
    if k and all((c.isascii() and (c.isalnum() or c in "_-")) for c in k):
        return k
    return json.dumps(k, ensure_ascii=False)

def toml_val(v):
    v = strip_none(v)
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)
    if isinstance(v, list):
        return "[" + ", ".join(toml_val(x) for x in v) + "]"
    if isinstance(v, dict):
        items = ", ".join(f"{toml_key(k)} = {toml_val(val)}" for k, val in v.items())
        return "{ " + items + " }"
    raise TypeError(f"Unsupported TOML value: {type(v)}")

lines = []
tables = []
array_tables = []

for k, v in data.items():
    if v is None:
        continue
    if isinstance(v, dict):
        if v:
            tables.append((k, v))
    elif isinstance(v, list) and v and all(isinstance(x, dict) for x in v):
        array_tables.append((k, v))
    else:
        lines.append(f"{toml_key(k)} = {toml_val(v)}")

for k, tbl in tables:
    lines.append("")
    lines.append(f"[{toml_key(k)}]")
    for tk, tv in tbl.items():
        if tv is not None:
            lines.append(f"{toml_key(tk)} = {toml_val(tv)}")

for k, items in array_tables:
    for item in items:
        lines.append("")
        lines.append(f"[[{toml_key(k)}]]")
        for ik, iv in item.items():
            if iv is None:
                continue
            lines.append(f"{toml_key(ik)} = {toml_val(iv)}")

out = "\n".join(lines)
tomllib.loads(out)
print(out)
' "$lib_file" > "$contents/Resources/manifest.toml"

    if [[ -n "$companion_script" ]]; then
        PLUGIN_VERSION="$plugin_version" \
        MAITILS_SIGN_IDENTITY="$SIGN_IDENTITY" \
        MAITILS_HARDENED_RUNTIME="$HARDENED_RUNTIME" \
            "$companion_script" "$contents/Resources" "$CHANNEL"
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
    fi

    # Sign inside-out WITHOUT --deep to preserve nested sandbox entitlements on .appex bundles.
    codesign_with_mode "$contents/MacOS/$lib_file"
    codesign_with_mode "$bundle_dir"

    local archive_name="${author}--${plugin_name}-${plugin_version}-macos-${ARCH}.tar.gz"
    local archive_path="$PLUGINS_DIST_DIR/$archive_name"
    tar -czf "$archive_path" -C "$PLUGINS_DIST_DIR" "${plugin_name}.maitilsplugin"
    rm -rf "$bundle_dir"

    local sha256
    sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
    local download_url="$archive_name"
    if [[ -n "$RELEASE_BASE_URL" ]]; then
        download_url="${RELEASE_BASE_URL%/}/${archive_name}"
    fi

    PLUGIN_RECORDS+=("$(printf '%s' "$manifest_json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
arch = sys.argv[1]
download_url = sys.argv[2]
sha256 = sys.argv[3]
target = f"macos-{arch}"
record = dict(data)
record.pop("library", None)
record.pop("native_ui", None)
record.pop("app_extension", None)
if not record.get("platforms"):
    record["platforms"] = ["macos"]
record["download_url"] = download_url
record["sha256"] = sha256
record["targets"] = {target: {"download_url": download_url, "sha256": sha256}}
print(json.dumps(record))
' "$ARCH" "$download_url" "$sha256")")
}

PLUGIN_RECORDS=()
package_rust_plugin "app-uninstaller" "maitils_plugin_app_uninstaller"
package_rust_plugin "automation"      "maitils_plugin_automation"
package_rust_plugin "audio-router"    "maitils_plugin_audio_router"
package_rust_plugin "menu-action"     "maitils_plugin_menu_action"
package_rust_plugin "menu-bar"        "maitils_plugin_menu_bar"
package_rust_plugin "superkey"        "maitils_plugin_superkey"
package_rust_plugin "clipboard"       "maitils_plugin_clipboard"
package_rust_plugin "command-palette" "maitils_plugin_command_palette"
package_rust_plugin "drop-shelf"      "maitils_plugin_drop_shelf"
package_rust_plugin "keep-awake"      "maitils_plugin_keep_awake"
package_rust_plugin "layout-fixer"    "maitils_plugin_layout_fixer"
package_rust_plugin "agent-noti"      "maitils_plugin_agent_noti"
package_rust_plugin "quicklook"       "maitils_plugin_quicklook" \
    "$SCRIPT_DIR/build-quicklook-appex.sh" \
    "$EXT_APP_NAME" \
    "MaitilsQuickLook.appex" \
    "$QL_APPEX_BUNDLE_ID" \
    "MaitilsQuickLook" \
    "MaitilsQuickLookThumbnail.appex" \
    "$QL_THUMB_BUNDLE_ID"
package_rust_plugin "screen-ocr"      "maitils_plugin_screen_ocr"
package_rust_plugin "window-layout"   "maitils_plugin_window_layout"
package_rust_plugin "workspace-flow"  "maitils_plugin_workspace_flow"

python3 -c 'import json,sys; print(json.dumps({"plugin_api_version":int(sys.argv[1]),"plugins":[json.loads(x) for x in sys.argv[2:]]}, indent=2))' \
    "$PLUGIN_API_VERSION" "${PLUGIN_RECORDS[@]}" > "$PLUGINS_DIST_DIR/catalog.json"

echo "Built $APP_BUNDLE and pure-Rust plugins catalog at $PLUGINS_DIST_DIR/catalog.json"
