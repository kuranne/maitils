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
├── plugins/                    # 11 standalone pure-Rust cdylib plugins (independent SemVer)
│   ├── agent-noti/
│   ├── automation/
│   ├── clipboard/
│   ├── keep-awake/
│   ├── layout-fixer/
│   ├── menu-action/
│   ├── menu-bar/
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

## Plugin Architecture (ABI v4)

Each plugin compiles to a standalone pure-Rust `cdylib` identified by a scoped ID (`<author>/<plugin>`, e.g. `kuranne/automation`) and packaged as `<author>--<plugin>-<version>-macos-<arch>.tar.gz` containing `<plugin>.maitilsplugin`.

- **Single Source of Truth**: Every plugin exports `maitils_plugin_manifest_json()` returning its full `PluginManifest` JSON (validated against ABI v4 and contribution ID ownership on load). `build-app.sh` extracts `manifest.toml` and `catalog.json` directly from the compiled `.dylib`s.
- **True Plugin-to-Plugin Bus (`PluginBus`)**: Plugins never import or hardcode each other's IDs. Instead, manifests declare 6 generic contribution types consumed dynamically by the host router and peer plugins (`Automation`, `Workspace Flow`, `Clipboard`, `Agent Noti`):
  1. `triggers` — Event IDs (`<author>/<plugin>.<key>`) pushed lazily via `PluginBus.emitTrigger` only when subscribed.
  2. `conditions` — Read-only predicate IDs (`bool` or `string`) evaluated lazily when a triggered rule inspects them.
  3. `url_actions` — Canonical `maitils://<author>/<plugin>/<action>[/<arg>]` routes (`maitils-dev://` on Dev) powering generic **"Insert Plugin Action…"** menus.
  4. `automation_actions` — Typed sequential actions with parameter specs (`text`, `int`, `double`, `bool`, `select`, `dynamic_select`) discovered dynamically by `kuranne/automation`.
  5. `workspace_overrides` — Per-workspace settings (`temporary` in-memory or `snapshot_stack` bounded 3-slot restore) discovered automatically by `Workspace Flow`.
  6. `services` — Generic capability `provider`/`consumer` bindings (e.g. `power.keep_awake`, `text.transform`).
- **Declarative Native UI**: Plugins implement `maitils_plugin_sdk::MaitilsPlugin` and emit JSON UI trees (`UiPage`, `UiSection`, `UiRow`, `UiOverlayList`, `UiFloatingRing`). User actions return `UiEvent` values and receive `HostEffect` commands executed by the native shell.
- **Stateless manifest localization**: Contribution descriptors carry an EN `label` default plus optional `labels` map (e.g. `{"th": "..."}`) resolved at render time without re-querying plugins.
- **Optional native OS UI + fallback**: Plugins may expose a per-OS C-ABI native view controller (`NSViewController` on macOS) with automatic fallback to `DeclarativePluginView`.
- **Crash-guard quarantine**: Persistent tracking at `<plugins_dir>/.crash-guard.json` isolates crashing plugins so Maitils can recover safely.
- **Companion app extensions**: Plugins declaring `[app_extension]` (e.g. `kuranne/quicklook`) bundle a sandboxed companion host (`Maitils Extension.app` / `Maitils Dev Extension.app`) signed inside-out **without `--deep`** so entitlements remain intact. Multiple extensions (Preview + Thumbnail) are grouped under one System Settings entry via `[[app_extension.extra_extensions]]`.
- **Store & verification**: Supports multiple `plugin_registry_urls` in `general.toml`. Downloads are verified against SHA-256 checksums in Rust before installation. Uninstalling removes `<plugins_dir>/<author>/<plugin>.maitilsplugin` while preserving the plugin's TOML config.
- **Independent plugin SemVer**: Core crates and the host app track the app release version, while each `plugins/<id>/Cargo.toml` tracks its own independent version.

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
│   └── <author>/
│       └── <plugin>.toml       # e.g. modules/kuranne/automation.toml
├── dock-profiles/
│   ├── original.plist          # Automatic backup before first switch
│   └── <profile-id>.plist
└── workspaces/
    └── <workspace-id>.toml     # Bunch-style workspace definitions (with plugin_overrides)
```

Persistent data lives under `$XDG_DATA_HOME/maitils/`:

- `plugins/<author>/<plugin>.maitilsplugin` — Installed bundles (plus `.crash-guard.json` at `plugins/`)
- `clipboard/` — `history.json` and capped image `blobs/`

### Live Reload & Migrations

- `ConfigFileWatcher` monitors `modules/<author>/` directories with `DispatchSource` (zero polling, atomic-rename safe); edits from either the UI or disk take effect immediately.
- Legacy single-level configs and `modules/kuranne/url-hook.toml` remain untouched on disk during non-destructive auto-migration to `modules/kuranne/automation.toml`.
