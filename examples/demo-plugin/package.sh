#!/usr/bin/env bash
set -euo pipefail

# Build and package examples/demo-plugin into a loadable ABI v5 .maitilsplugin bundle,
# release tarball, and catalog.json for local testing or custom Store repositories.
#
# Usage:
#   ./examples/demo-plugin/package.sh [--install-dev]

INSTALL_DEV=0
if [[ "${1:-}" == "--install-dev" ]]; then
    INSTALL_DEV=1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="$SCRIPT_DIR/dist"
LIB_STEM="maitils_plugin_demo"
LIB_FILE="lib${LIB_STEM}.dylib"
EXPECTED_ABI="5"
SIGN_IDENTITY="${MAITILS_SIGN_IDENTITY:--}"
ARCH="$(uname -m)"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-}"

cargo build --release --manifest-path "$SCRIPT_DIR/Cargo.toml"

# Resolve target dir from cargo metadata so the script works inside or outside a workspace.
TARGET_DIR="$(cargo metadata --no-deps --format-version 1 --manifest-path "$SCRIPT_DIR/Cargo.toml" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["target_directory"])')"
BUILT_DYLIB="$TARGET_DIR/release/$LIB_FILE"
if [[ ! -f "$BUILT_DYLIB" ]]; then
    echo "Error: Built dylib not found at $BUILT_DYLIB" >&2
    exit 1
fi

MANIFEST_JSON="$(python3 - "$BUILT_DYLIB" "$EXPECTED_ABI" <<'PY'
import ctypes
import json
import sys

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
expected = int(sys.argv[2])
if entry.abi_major != expected:
    raise RuntimeError(f"Expected ABI major {expected}, got {entry.abi_major}")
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
if data.get("plugin_api_version") != expected:
    raise RuntimeError(f"Expected plugin_api_version {expected}, got {data.get('plugin_api_version')}")
print(json.dumps(data))
PY
)"

PLUGIN_ID="$(printf '%s' "$MANIFEST_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
AUTHOR="${PLUGIN_ID%%/*}"
PLUGIN_NAME="${PLUGIN_ID#*/}"
DISPLAY_NAME="$(printf '%s' "$MANIFEST_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
PLUGIN_VERSION="$(printf '%s' "$MANIFEST_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"

rm -rf "$DIST_DIR"
BUNDLE_DIR="$DIST_DIR/${PLUGIN_NAME}.maitilsplugin"
CONTENTS_DIR="$BUNDLE_DIR/Contents"
mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"

cp "$BUILT_DYLIB" "$CONTENTS_DIR/MacOS/$LIB_FILE"
chmod +x "$CONTENTS_DIR/MacOS/$LIB_FILE"
install_name_tool -id "@loader_path/$LIB_FILE" "$CONTENTS_DIR/MacOS/$LIB_FILE"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${LIB_FILE}</string>
    <key>CFBundleIdentifier</key>
    <string>local.maitils.plugin.${AUTHOR}.${PLUGIN_NAME}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
    <key>CFBundleShortVersionString</key>
    <string>${PLUGIN_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
</dict>
</plist>
EOF

MANIFEST_JSON="$MANIFEST_JSON" python3 - "$LIB_FILE" <<'PY' > "$CONTENTS_DIR/Resources/manifest.toml"
import json
import os
import sys
import tomllib

data = json.loads(os.environ["MANIFEST_JSON"])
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
        return "{ " + ", ".join(f"{toml_key(k)} = {toml_val(val)}" for k, val in v.items()) + " }"
    raise TypeError(f"Unsupported TOML value: {type(v)}")

scalars, tables, arrays = [], [], []
for k, v in data.items():
    if v is None:
        continue
    if isinstance(v, dict):
        tables.append((k, v))
    elif isinstance(v, list) and v and all(isinstance(item, dict) for item in v):
        arrays.append((k, v))
    else:
        scalars.append((k, v))

lines = [f"{toml_key(k)} = {toml_val(v)}" for k, v in scalars]
for k, tbl in tables:
    lines.extend(["", f"[{toml_key(k)}]"])
    for tk, tv in tbl.items():
        if tv is not None:
            lines.append(f"{toml_key(tk)} = {toml_val(tv)}")
for k, items in arrays:
    for item in items:
        lines.extend(["", f"[[{toml_key(k)}]]"])
        for ik, iv in item.items():
            if iv is not None:
                lines.append(f"{toml_key(ik)} = {toml_val(iv)}")

out = "\n".join(lines)
tomllib.loads(out)
print(out)
PY

codesign --force --sign "$SIGN_IDENTITY" "$CONTENTS_DIR/MacOS/$LIB_FILE"
codesign --force --sign "$SIGN_IDENTITY" "$BUNDLE_DIR"

ARCHIVE_NAME="${AUTHOR}--${PLUGIN_NAME}-${PLUGIN_VERSION}-macos-${ARCH}.tar.gz"
ARCHIVE_PATH="$DIST_DIR/$ARCHIVE_NAME"
tar -czf "$ARCHIVE_PATH" -C "$DIST_DIR" "${PLUGIN_NAME}.maitilsplugin"
SHA256="$(shasum -a 256 "$ARCHIVE_PATH" | awk '{print $1}')"

if [[ -n "$RELEASE_BASE_URL" ]]; then
    DOWNLOAD_URL="${RELEASE_BASE_URL%/}/${ARCHIVE_NAME}"
else
    DOWNLOAD_URL="file://${ARCHIVE_PATH}"
fi

MANIFEST_JSON="$MANIFEST_JSON" python3 - "$EXPECTED_ABI" "$ARCH" "$DOWNLOAD_URL" "$SHA256" <<'PY' > "$DIST_DIR/catalog.json"
import json
import os
import sys

data = json.loads(os.environ["MANIFEST_JSON"])
abi_ver = int(sys.argv[1])
arch = sys.argv[2]
download_url = sys.argv[3]
sha256 = sys.argv[4]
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

print(json.dumps({"plugin_api_version": abi_ver, "plugins": [record]}, indent=2))
PY

echo "Packaged $PLUGIN_ID v$PLUGIN_VERSION (ABI v$EXPECTED_ABI):"
echo "  Bundle:  $BUNDLE_DIR"
echo "  Archive: $ARCHIVE_PATH"
echo "  Catalog: $DIST_DIR/catalog.json"
echo "  SHA-256: $SHA256"

if [[ "$INSTALL_DEV" == "1" ]]; then
    DEV_PLUGIN_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/maitils-dev/plugins/${AUTHOR}/${PLUGIN_NAME}.maitilsplugin"
    rm -rf "$DEV_PLUGIN_DIR"
    mkdir -p "$(dirname "$DEV_PLUGIN_DIR")"
    ditto "$BUNDLE_DIR" "$DEV_PLUGIN_DIR"
    echo "Installed into Maitils Dev: $DEV_PLUGIN_DIR"
    echo "Restart Maitils Dev (or reload plugins) to try it in Features."
fi
