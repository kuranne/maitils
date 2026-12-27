<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon/maitils-icon-dark.svg">
    <img alt="Maitils icon" src="assets/icon/maitils-icon-light.svg" width="128" height="128">
  </picture>
</p>

# Maitils

A cross-platform modular utility host with a **Rust core** (`serde` + `toml` + `serde_json`) and **native OS shells**. macOS is implemented first with a Vorssaint-inspired single-window SwiftUI interface (no menu bar extra or `LSUIElement` agent).

## App Icon

Source SVGs and the Apple Icon Composer bundle live at:

- Standalone SVGs: [assets/icon/maitils-icon-light.svg](assets/icon/maitils-icon-light.svg) and [assets/icon/maitils-icon-dark.svg](assets/icon/maitils-icon-dark.svg)
- Flat 1024×1024 Liquid Glass layers: `assets/icon/layers/`
- Icon Composer bundle: [platforms/macos/Resources/AppIcon.icon](platforms/macos/Resources/AppIcon.icon) (compiled into `Assets.car` + fallback `AppIcon.icns` via `xcrun actool` during `./platforms/macos/scripts/build-app.sh`)

## Architecture

```text
utils/
├── Cargo.toml                  # Rust workspace
├── core/
│   ├── maitils-core/           # Pure Rust core: per-module XDG TOML config, registry, Music Action / Super Key / Clipboard state machines
│   └── maitils-ffi/            # C ABI (staticlib/cdylib) + include/maitils.h for Swift / C# .NET shells
└── platforms/
    └── macos/                  # Native SwiftUI shell + live file watcher + MediaRemoteAdapter / AppKit adapters
```

- **Windows (planned)**: C# .NET shell linking `maitils_ffi.dll`.
- **Linux (planned)**: Native Rust shell using `maitils-core` directly.
- **macOS (implemented)**: Native SwiftUI shell linking `libmaitils_ffi.a` statically.

## Modules

### Music Action

`Music Action` (formerly `Muactln`) listens for media playback state changes via `MediaRemoteAdapter` (event-driven, zero polling, stopped immediately when disabled) and opens configurable links when whitelisted apps or browser tabs play or pause.

- Accepts **any valid URL scheme** (e.g. `shortcuts://...`, `https://...`, or custom app schemes).
- Supports a generic **Run Only When Running** watch list (`required_running_apps`) so links only fire when at least one watched app is currently running (leave empty to always run).
- Supports app whitelists (bundle ID, localized name, or app picker) and browser website whitelists (Safari, Safari TP, Chrome, Chrome Canary, Arc, Brave, Edge, Vivaldi, Opera).

### Super Key

`Super Key` turns a single physical key into a multi-modifier chord when held, or a quick-tap key when released rapidly (zero-allocation Rust state machine behind a macOS `CGEventTap`).

- Defaults: **Right Option (`⌥`)** trigger (keeping Caps Lock free for EN/TH switching), **`⌃⌥⌘` Super** chord (`include_shift = false` so `Super+Shift+<key>` works for upcoming FIFO paste), and **Escape** on quick tap (`250ms`).
- Optional **Caps Lock** trigger automatically remaps Caps Lock → F18 via `hidutil` while active and restores the default mapping on disable or exit.

### Clipboard (Maccy + Always-on FIFO)

`Clipboard` provides a non-activating, keyboard-first history popup (`⌥V`) and **Always-on FIFO Sequential Paste** (`⌥⇧V`, clear queue with `⌥⇧R`) — all hotkeys are independent of Super Key and can be re-recorded in the GUI.

- **Disk-safe storage**: Plain text stored inline (capped at `max_text_bytes`, default 256 KB); copied files of **any type** store only path references (zero file copying); screenshots/images are saved under `$XDG_DATA_HOME/maitils/clipboard/blobs/` only when under `max_image_bytes` (default 5 MB) and automatically cleaned up on eviction/delete.
- **Privacy**: Automatically ignores password manager concealed/transient pasteboard types and configurable `ignored_apps`.

## Per-Module Configuration (Live Reload)

Each module keeps its own TOML file under `$XDG_CONFIG_HOME/maitils` (default `~/.config/maitils`):

```text
~/.config/maitils/
├── general.toml
└── modules/
    ├── music-hook.toml
    ├── superkey.toml
    └── clipboard.toml
```

- Changes made in the GUI or saved directly to any `.toml` file on disk are watched with `DispatchSource` (zero polling, atomic-rename safe) and **take effect immediately** by re-evaluating the current media state with `0ms` delay.
- Changing `adapter_script` or `adapter_framework` automatically restarts the media stream subprocess.
- Upgrading from an earlier `modules/music-action.toml`, `modules/muactln.toml`, or single-file `config.toml` automatically migrates settings into `modules/music-hook.toml` (and populates `required_running_apps` when `wallpapermachine://` URLs were used) without deleting the legacy file.

## Task Runner (`run-cli` & `/run-workflow`)

Build, lint, test, and verification tasks are declared in [Run.toml](Run.toml):

```bash
# List declared tasks
run --list --json

# Run combined tasks
run test --json
run build --json
run check --json
```

For orchestrated multi-stage execution (parallel Rust tests + macOS lint, Rust core build, then sequential Swift test/build/bundle verification via `run --json`), use [scripts/build_test_workflow.py](scripts/build_test_workflow.py) with `/run-workflow`:

- `mode`: `"check"` (default), `"test"`, or `"build"`

## Build & Test

```bash
# Rust core & FFI tests
cargo test

# Build release Rust static library
cargo build --release -p maitils-ffi

# macOS Swift FFI bridge + live watcher tests & release app bundle (dist/Maitils.app)
swift test --package-path platforms/macos
./platforms/macos/scripts/build-app.sh release
```

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for the `feat/** -> squash pr -> dev -> release -> main -> dev` git workflow, commit conventions, and verification steps.
