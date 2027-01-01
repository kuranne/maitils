# Architecture & Configuration

Maitils separates pure business logic, configuration schemas, and state machines in **Rust** from thin **native OS shells** so platform UIs stay fast, minimal, and idiomatic.

## Workspace Layout

```text
utils/
├── Cargo.toml                  # Rust workspace root
├── Run.toml                    # Declarative tasks for run (https://github.com/kuranne/run.git)
├── core/
│   ├── maitils-abi/            # Zero-dep #[repr(C)] ABI v5 + include/maitils_abi.h (QueryInterface)
│   ├── maitils-plugin-sdk/     # Stateful plugin trait, open UI/effect builders & export macro
│   ├── maitils-core/           # Neutral PluginBus, v5 loader, XDG TOML store, migrations, engines
│   └── maitils-ffi/            # QueryInterface-first C ABI (`maitils_runtime_get_extension`)
├── plugins/                    # 16 standalone pure-Rust cdylib plugins (independent SemVer)
│   ├── agent-noti/
│   ├── app-uninstaller/
│   ├── audio-router/
│   ├── automation/
│   ├── clipboard/
│   ├── command-palette/
│   ├── drop-shelf/
│   ├── keep-awake/
│   ├── layout-fixer/
│   ├── menu-action/
│   ├── menu-bar/
│   ├── quicklook/
│   ├── screen-ocr/
│   ├── superkey/
│   ├── window-layout/
│   └── workspace-flow/
├── examples/
│   └── demo-plugin/            # Runnable third-party ABI v5 reference plugin & packager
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

## Plugin Architecture (ABI v5)

Each plugin compiles to a standalone pure-Rust `cdylib` identified by a scoped ID (`<author>/<plugin>`, e.g. `kuranne/automation`) and packaged as `<author>--<plugin>-<version>-macos-<arch>.tar.gz` containing `<plugin>.maitilsplugin`.

- **Zero-Dependency Interface Crate (`core/maitils-abi`)**: Pure `#[repr(C)]` ABI contract mirroring `include/maitils_abi.h`. Every versioned vtable starts with `uint32_t struct_size`, and optional extensions chain via `MaitilsExtHeader` (`type_id` = 64-bit FNV-1a hash, `struct_size`, `flags` incl. `MUST_UNDERSTAND`, `next`).
- **Single Export & Bidirectional `QueryInterface`**: Plugins export a single C symbol (`maitils_plugin_entry()`) returning a factory (`maitils.plugin.factory/1`) that instantiates a stateful `MaitilsPlugin` (`init` / `start` / `stop` / `destroy` / `get_extension`) bound to a verified, plugin-scoped `MaitilsHost`. Core FFI (`maitils.h`) is likewise QueryInterface-first via `maitils_runtime_get_extension(runtime, cap_id)` (`maitils.core.{bus,plugins,config,superkey,clipboard,automation,workspace}/1`).
- **FFI String & Buffer Contract**: `char *` returns from `maitils.core.*` vtables are NUL-terminated UTF-8 strings freed via `maitils_string_free`; length-delimited/binary payloads use `MaitilsOwnedBuffer` freed via `maitils_buffer_free`. C# .NET P/Invoke bindings on Windows must marshal `const char *` parameters explicitly as UTF-8 (`[MarshalAs(UnmanagedType.LPUTF8Str)]`).
- **Neutral Dynamic `PluginBus` (`core/maitils-core/src/bus/`)**: Domain-agnostic Rust broker exposed to both plugins (`maitils.host.bus/1`) and native OS shells (`maitils.core.bus/1`). Provides 3 generic primitives with zero core domain coupling:
  1. **Pub/Sub Event Mesh**: `subscribe` / `publish` (`MaitilsByteSlice` + `content_type`, JSON or raw binary e.g. `image/png`) + lazy `watch_interest` counts (`0 <-> >0`) for zero idle overhead.
  2. **Dynamic RPC**: `register_rpc` / `call_rpc` with lock-free callback invocation and strict teardown before `dlclose`.
  3. **Generic Contract Registry**: `PluginManifest.contracts: Vec<ContractEntry { contract_type, id, descriptor }>` plus runtime `advertise_contract` / `discover_contracts`. Standard plugin-defined contract schemas include `kuranne/automation.{trigger,condition,action}/1`, `kuranne/workspace-flow.override/1`, `maitils.url.action/1`, and `maitils.service/1`.
- **Scoped Bus Security**: `publish`, `register_rpc`, and `advertise_contract` (`id`) require the `<author>/<plugin>.` prefix stamped onto the bound `MaitilsHost`; cross-namespace publishing requires the explicit opt-in `bus.publish_any` manifest permission reviewed in the Store consent sheet.
- **Open Capability-ID UI & Effects**: Wire format uses `{ kind, payload, ext? }` envelopes (`maitils.ui.*/1`, `maitils.event.*/1`, `maitils.effect.*/1`) backed by ergonomic typed builders in `maitils-plugin-sdk`. Hosts gracefully fall back/skip unknown `kind` values instead of failing to decode.
- **Single Source of Truth**: `build-app.sh` invokes `maitils_plugin_entry()->get_factory("maitils.plugin.factory/1")->get_manifest_json()` to emit validated `manifest.toml` and `catalog.json` directly from the compiled `.dylib`s. See [Plugin Development Guide](plugin-development.md) and `examples/demo-plugin/` to build third-party plugins.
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
