# Architecture & Configuration

Maitils separates pure business logic, configuration schemas, and state machines in **Rust** from thin **native OS shells** so platform UIs stay fast, minimal, and idiomatic.

## Workspace Layout

```text
utils/
├── Cargo.toml                  # Rust workspace root
├── Run.toml                    # Declarative tasks for run (https://github.com/kuranne/run.git)
├── core/
│   ├── maitils-plugin-sdk/     # Pure-Rust plugin trait, UI schema & C-ABI export macros
│   ├── maitils-core/           # XDG TOML config store, migrations, registry, core engines
│   └── maitils-ffi/            # Panic-safe C ABI (staticlib/cdylib) + include/maitils.h
├── plugins/                    # 9 standalone pure-Rust cdylib plugins (independent SemVer)
│   ├── agent-meter/
│   ├── clipboard/
│   ├── keep-awake/
│   ├── layout-fixer/
│   ├── music-hook/
│   ├── music-spotlight/
│   ├── quicklook/
│   ├── superkey/
│   └── workspace-flow/
├── platforms/
│   └── macos/                  # Native SwiftUI/AppKit shell, MaitilsBridgeKit, Maitils.xcodeproj
├── assets/icon/                # Light/Dark SVGs and Liquid Glass layer assets
├── docs/                       # Detailed documentation
└── scripts/                    # Multi-stage workflow orchestration (build_test_workflow.py)
```

## Platform Roadmap

- **macOS (implemented)**: Native SwiftUI + AppKit shell linking `target/release/libmaitils_ffi.a` statically (macOS 27.0 SDK, Apple Silicon).
- **Windows (planned)**: C# .NET shell linking `maitils_ffi.dll`.
- **Linux (planned)**: Native Rust shell using `maitils-core` directly.

## Plugin Architecture (ABI v2)

Each plugin compiles to a standalone pure-Rust `cdylib` packaged as `<id>.maitilsplugin` with `Contents/Resources/manifest.toml`.

- **Declarative Native UI**: Plugins implement `maitils_plugin_sdk::MaitilsPlugin` and emit JSON UI trees (`UiPage`, `UiSection`, `UiRow`, `UiOverlayList`, `UiFloatingRing`). User actions return `UiEvent` values and receive `HostEffect` commands executed by the native shell.
- **Optional native OS UI + fallback**: Plugins may expose a per-OS C-ABI native view controller (`NSViewController` on macOS) with automatic fallback to `DeclarativePluginView`.
- **Crash-guard quarantine**: Persistent tracking at `<plugins_dir>/.crash-guard.json` isolates crashing plugins so Maitils can recover safely.
- **Companion app extensions**: Plugins declaring `[app_extension]` (e.g. `quicklook`) bundle a sandboxed companion host (`Maitils Extension.app` / `Maitils Dev Extension.app`) signed inside-out **without `--deep`** so entitlements remain intact. Multiple extensions (Preview + Thumbnail) are grouped under one System Settings entry via `[[app_extension.extra_extensions]]`.
- **Store & verification**: Supports multiple `plugin_registry_urls` in `general.toml`. Downloads are verified against SHA-256 checksums in Rust before installation. Uninstalling removes `.maitilsplugin` while preserving the plugin's TOML config.
- **Independent plugin SemVer**: Core crates and the host app share the app release version (`0.4.0`), while each `plugins/<id>/Cargo.toml` tracks its own independent version.

## Host App Lifecycle (macOS)

- **Single-window architecture**: Styled after Apple System Settings with unified Liquid Glass navigation (`Installed` | `Store` | `Shortcuts` | `General`). No `MenuBarExtra` or `LSUIElement` agent is used.
- **Background memory behavior**: Closing the main window sets `isMainWindowVisible = false` to tear down the heavy Settings view tree while keeping background listeners active.
  - Default (`keep_dock_icon_when_closed = false`): switches to `NSApp.setActivationPolicy(.accessory)` (hidden from Dock).
  - Optional (`keep_dock_icon_when_closed = true` in **General → Startup**): stays `.regular` so the Dock icon and dynamic right-click menu (`Workspace ▸`, `Dock Profile ▸`, `Open Switcher…`) remain available anytime.

## XDG Configuration & Live Reload

Per-module configs live under `$XDG_CONFIG_HOME/maitils` (default `~/.config/maitils`; isolated to `maitils-dev` when running `Maitils Dev.app`):

```text
~/.config/maitils/
├── general.toml                # Registries, plugin toggle hotkeys, keep_dock_icon_when_closed
├── modules/
│   ├── music-hook.toml
│   ├── superkey.toml
│   ├── clipboard.toml
│   └── <plugin-id>.toml
├── dock-profiles/
│   ├── original.plist          # Automatic backup before first switch
│   └── <profile-id>.plist
└── workspaces/
    └── <workspace-id>.toml     # Bunch-style workspace definitions
```

Persistent data lives under `$XDG_DATA_HOME/maitils/`:

- `plugins/` — Installed `.maitilsplugin` bundles and `.crash-guard.json`
- `clipboard/` — `history.json` and capped image `blobs/`

### Live Reload & Migrations

- Config files are watched with `DispatchSource` (zero polling, atomic-rename safe); edits from either the UI or disk take effect immediately.
- Legacy `modules/music-action.toml`, `modules/muactln.toml`, and single-file `config.toml` are automatically migrated to `modules/music-hook.toml` **without deleting** legacy files.
- When `wallpapermachine://` URLs are found during legacy migration, `required_running_apps` is populated automatically.
