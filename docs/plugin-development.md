# Plugin Development Guide (ABI v5)

This guide walks through creating, testing, packaging, and distributing a **pure-Rust ABI v5 plugin** for Maitils — with **zero Swift host code** required. A complete runnable reference lives in [`examples/demo-plugin/`](../examples/demo-plugin/).

---

## 1. Architecture at a Glance

Maitils loads plugins dynamically as `.maitilsplugin` bundles containing a single Rust `cdylib` that exports one C symbol: `maitils_plugin_entry()`.

- **Zero host code for standard plugins**: Any plugin installed without a custom native adapter automatically runs through the host's `GenericPureRustCapability`, rendering declarative UI (`maitils.ui.*/1`) natively as macOS System Settings controls and executing built-in effects (`maitils.effect.*/1`).
- **Scoped IDs**: Every plugin must use a lowercase `<author>/<plugin>` ID (for example `example/demo-plugin`). All contracts and bus topics you publish must start with `<author>/<plugin>.`.
- **Independent SemVer**: Track your plugin's own version in `Cargo.toml`; `manifest().version` must match `Cargo.toml`.
- **Zero idle overhead**: Disabled plugins must release listeners, timers, and subprocesses immediately. Use `on_topic_interest` to skip work when nobody is subscribed to your bus topics.

---

## 2. Quick Start (`examples/demo-plugin`)

### Directory Layout

```text
my-plugin/
├── Cargo.toml
├── package.sh          # Builds cdylib, extracts manifest.toml, signs & creates catalog.json
└── src/
    └── lib.rs          # Implements MaitilsPlugin + calls export_maitils_plugin!
```

### `Cargo.toml`

Set `crate-type = ["cdylib", "rlib"]` (the `rlib` lets `cargo test` run cleanly alongside the dynamic library):

```toml
[package]
name = "maitils-plugin-demo"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib", "rlib"]

[dependencies]
# Inside an external repo, pin a Maitils release tag:
maitils-plugin-sdk = { git = "https://github.com/kuranne/maitils.git", tag = "v0.10.0" }
serde_json = "1"
```

### Implementing `MaitilsPlugin`

```rust
use std::collections::BTreeMap;
use maitils_plugin_sdk::{
    export_maitils_plugin, platform_library_filename, HostEffect, HostHandle,
    MaitilsPlugin, PluginActionResponse, PluginManifest, UiEvent, UiEventEnvelope,
    UiPage, UiRow, UiSection, PLUGIN_API_VERSION,
};
use serde_json::{json, Value};

pub struct DemoPlugin {
    host: HostHandle,
    ping_count: u64,
    bus_subscribers: u32,
}

impl MaitilsPlugin for DemoPlugin {
    fn manifest() -> PluginManifest {
        PluginManifest {
            id: "example/demo-plugin".into(),
            name: "Demo Plugin".into(),
            category: "Developer".into(),
            categories: vec!["Developer".into(), "Utilities".into()],
            version: env!("CARGO_PKG_VERSION").into(),
            plugin_api_version: PLUGIN_API_VERSION,
            summary: "Reference ABI v5 plugin.".into(),
            system_image: "sparkles".into(),
            tint: "indigo".into(),
            library: platform_library_filename("maitils_plugin_demo"),
            platforms: vec!["macos".into()],
            native_ui: BTreeMap::new(),
            permissions: Vec::new(),
            app_extension: None,
            contracts: Vec::new(),
        }
    }

    fn create(host: HostHandle) -> Self {
        Self { host, ping_count: 0, bus_subscribers: 0 }
    }

    fn on_topic_interest(&mut self, topic: &str, subscriber_count: u32) {
        if topic == "example/demo-plugin.ping" {
            self.bus_subscribers = subscriber_count;
        }
    }

    fn render_ui(&self, ctx: &Value) -> UiPage {
        let enabled = ctx.get("enabled").and_then(Value::as_bool).unwrap_or(false);
        UiPage {
            title: "Demo Plugin".into(),
            subtitle: "Pure-Rust ABI v5 plugin".into(),
            system_image: "sparkles".into(),
            tint: "indigo".into(),
            help_text: "Describe how to use your plugin here.".into(),
            enabled,
            sections: vec![UiSection {
                title: Some("Status".into()),
                info_text: None,
                rows: vec![UiRow::Status {
                    label: "Pings".into(),
                    value: self.ping_count.to_string(),
                    is_warning: false,
                    monospace: true,
                }
                .into()],
            }],
        }
    }

    fn handle_event(&mut self, _ctx: &Value, envelope: UiEventEnvelope) -> PluginActionResponse {
        match envelope.as_standard_event() {
            Some(UiEvent::SetEnabled { value }) => {
                PluginActionResponse::single(HostEffect::SetField {
                    key: "enabled".into(),
                    value: json!(value),
                })
            }
            _ => PluginActionResponse::none(),
        }
    }
}

export_maitils_plugin!(DemoPlugin);
```

Lifecycle hooks available on `MaitilsPlugin`:

| Hook | When Called | Typical Use |
| --- | --- | --- |
| `manifest()` | Static metadata query (packaging & Store) | Declare ID, version, permissions, and initial `contracts` |
| `create(host)` | Instantiation with plugin-scoped `HostHandle` | Initialize state, store `host` |
| `init(&mut self)` | Once after `create` | Query initial `host.subscriber_count(...)` |
| `start(&mut self)` | When activated | Start event-driven listeners if enabled |
| `stop(&mut self)` | Before `bus.unregister_owner` & `destroy` | Tear down listeners, threads, and assertions |
| `on_topic_interest` | Subscriber count changes (`0 <-> >0`) | Gate expensive watchers for zero idle overhead |

---

## 3. Declarative UI Reference (`maitils.ui.*/1`)

Every `UiRow` converts into an open `UiNode { kind, payload, ext }` envelope via `.into()`. Hosts skip unknown `kind` values gracefully, keeping ABI v5 forward-compatible.

| `UiRow` Variant | Wire `kind` | Native macOS Control |
| --- | --- | --- |
| `Status` | `maitils.ui.status/1` | Plain status text (`.secondary` or `.orange` warning) |
| `StatusWithActions` | `maitils.ui.status_with_actions/1` | Status text with inline action buttons |
| `Toggle` | `maitils.ui.toggle/1` | Inline switch with optional description / path preview |
| `TextField` | `maitils.ui.text_field/1` | Text input with placeholder and optional trailing button |
| `IntField` | `maitils.ui.int_field/1` | Blank-friendly integer field (`min` / `max` / `default_value`) |
| `DoubleField` | `maitils.ui.double_field/1` | Blank-friendly floating-point field (`min` / `default_value`) |
| `Picker` | `maitils.ui.picker/1` | Pop-up menu or segmented control (`segmented: true`) |
| `EditableList` | `maitils.ui.editable_list/1` | Add (`+`), remove (`−`), double-click **Edit**, drag reorder |
| `ActionBar` | `maitils.ui.action_bar/1` | Leading / trailing button row |
| `CompactDetail` | `maitils.ui.compact_detail/1` | Key/value detail row with caption and up to 2 buttons |
| `ErrorCaption` | `maitils.ui.error_caption/1` | Muted inline error message |

### Localization (`en` / `th`)

The host injects `"locale"` (for example `"en"` or `"th"`) into the `ctx` JSON passed to `render_ui` and `handle_event`. Use the SDK helpers:

```rust
use maitils_plugin_sdk::{resolve_locale, t};

let loc = resolve_locale(ctx);
let label = t(loc, "Send Toast", &[("th", "ส่งแจ้งเตือน")]);
```

---

## 4. Events & Built-in `HostEffect` Reference

Decode incoming `UiEventEnvelope` values with `envelope.as_standard_event()`, and return one or more `HostEffect` values via `PluginActionResponse::single(...)` or `PluginActionResponse::from_effects([...])`.

### Standard `UiEvent` Variants

- Settings state: `SetEnabled`, `SetBool`, `SetString`, `SetInt`, `SetDouble`, `ResetDefaults`
- Editable lists: `AddListItem`, `RemoveListItem`, `EditListItem`, `MoveListItem`
- User actions: `TriggerAction { id }`, `SelectOverlayItem { id }`
- Specialized host hooks: `TransformText`, `MeterUpdate`, `AgentSignal`, `SavePosition`

### Built-in `HostEffect` Variants Handled by the Host

| `HostEffect` | Host Behavior |
| --- | --- |
| `SetField { key, value }` | Writes key atomically to `~/.config/maitils/modules/<author>/<plugin>.toml` |
| `ListAdd` / `ListRemove` / `ListReplace` / `ListMove` | Mutates a TOML string array safely (deduped) |
| `ShowToast { toast }` | Displays a click-through Liquid Glass HUD toast (`notch` or `dock`) with optional sound |
| `ShowOverlayList { list }` | Opens the searchable floating quick picker; selection fires `UiEvent::SelectOverlayItem` |
| `CopyText { text }` | Copies text to the system pasteboard |
| `PlaySound { name }` | Plays a named macOS system sound (e.g. `"Glass"`) |
| `OpenUrl { url }` / `OpenPath { path }` / `RevealPath { path }` | Opens a URL/file or reveals a path in Finder |
| `CapabilityAction { action }` | Built-in host actions: `"reveal_config"`, `"open_config"`, `"request_accessibility"`, `"open_accessibility_settings"` |
| `ResetDefaults` | Clears plugin TOML overrides and resets `enabled` to `false` |

All config values persist under `~/.config/maitils/modules/<author>/<plugin>.toml` (or `~/.config/maitils-dev/...` in Dev builds) and live-reload via `DispatchSource` when edited on disk.

---

## 5. Neutral `PluginBus` & Contracts

`HostHandle` exposes the domain-agnostic Neutral `PluginBus` directly to Rust plugins:

| Method | Purpose |
| --- | --- |
| `host.publish(topic, bytes, content_type)` | Publish JSON or binary payloads (`topic` must start with `<author>/<plugin>.` unless `bus.publish_any` permission is granted) |
| `host.subscriber_count(topic)` | Check active subscriber count before doing expensive work |
| `host.advertise_contract(contract_type, id, json)` | Dynamically register a contract at runtime (cleaned up on unload) |
| `host.withdraw_contract(contract_type, id)` | Withdraw a runtime contract |
| `host.call_rpc(endpoint, req, content_type)` | Synchronous RPC call into another plugin's registered endpoint |
| `host.read_config_json()` / `write_config_json(json)` | Read or write this plugin's XDG TOML config as JSON |
| `host.supports_ui_kind(kind_id)` | Check whether the host shell renders a custom UI/effect capability ID |

### Standard Manifest Contract Types

Declare static integrations in `manifest().contracts` using `ContractEntry::*` builders so `Automation`, `Workspace Flow`, and peer plugins discover your plugin automatically:

- `ContractEntry::automation_trigger(TriggerContribution)` (`kuranne/automation.trigger/1`)
- `ContractEntry::automation_condition(ConditionContribution)` (`kuranne/automation.condition/1`)
- `ContractEntry::automation_action(AutomationActionContribution)` (`kuranne/automation.action/1`)
- `ContractEntry::workspace_override(WorkspaceOverrideContribution)` (`kuranne/workspace-flow.override/1`)
- `ContractEntry::url_action(plugin_id, UrlActionContribution)` (`maitils.url.action/1`)
- `ContractEntry::service(plugin_id, ServiceContribution)` (`maitils.service/1`)

### Namespace Security

- Publishing, registering RPC endpoints, or advertising contracts outside your `<author>/<plugin>.` prefix is denied by default.
- Cross-namespace publishing requires declaring the opt-in `bus.publish_any` permission in `manifest().permissions`, which users review in the Store consent sheet before installing.

---

## 6. Packaging, Signing & Local Testing

### `.maitilsplugin` Bundle Structure

```text
demo-plugin.maitilsplugin/
└── Contents/
    ├── Info.plist
    ├── MacOS/
    │   └── libmaitils_plugin_demo.dylib   # install_name @loader_path/...
    └── Resources/
        └── manifest.toml                  # Extracted from maitils_plugin_entry()
```

### Build & Package the Demo Plugin

```bash
# Run unit tests (warnings denied)
RUSTFLAGS="-D warnings" cargo test -p maitils-plugin-demo

# Build release dylib, verify ABI v5 via ctypes, sign, archive, and emit catalog.json
./examples/demo-plugin/package.sh

# Optional: install directly into Maitils Dev for immediate testing
./examples/demo-plugin/package.sh --install-dev
```

Output inside `examples/demo-plugin/dist/`:

- `demo-plugin.maitilsplugin` — Ready-to-load macOS bundle (ad-hoc signed by default; set `MAITILS_SIGN_IDENTITY` to sign with a certificate)
- `example--demo-plugin-0.1.0-macos-arm64.tar.gz` — Release tarball matching `<author>--<plugin>-<version>-<os>-<arch>.tar.gz`
- `catalog.json` — Store registry index with SHA-256 verification metadata

### Testing via a Custom Store Repository

1. Run `./examples/demo-plugin/package.sh`.
2. Open **Maitils Dev → Settings → Plugin Repositories** and add `file:///path/to/examples/demo-plugin/dist/catalog.json` (or host `catalog.json` + tarball on GitHub Releases and set `RELEASE_BASE_URL`).
3. Visit the **Store** tab and click **Install** on **Demo Plugin**.

### Publishing a Third-Party Plugin

1. Set `RELEASE_BASE_URL="https://github.com/<you>/<repo>/releases/download/v0.1.0"` and run `./package.sh`.
2. Upload both `<author>--<plugin>-<version>-macos-arm64.tar.gz` and `catalog.json` to your GitHub Release.
3. Users add `https://github.com/<you>/<repo>/releases/download/v0.1.0/catalog.json` (or a stable `latest/download/catalog.json` URL) in Maitils **Settings → Plugin Repositories**.

---

## 7. Testing & Quality Checklist

- [ ] `manifest().plugin_api_version == PLUGIN_API_VERSION` and `manifest().version` matches `Cargo.toml`
- [ ] All IDs pass `parse_scoped_plugin_id` and `validate_contribution_id`
- [ ] Unit tests cover `render_ui` (EN & TH) and all `handle_event` branches using `unsafe { HostHandle::from_raw(std::ptr::null()) }`
- [ ] `RUSTFLAGS="-D warnings" cargo test` passes with zero warnings
- [ ] No hardcoded personal paths, bundle IDs, or URLs; all settings live in XDG TOML
- [ ] Zero idle overhead when disabled or when `subscriber_count == 0`
- [ ] Package script verifies `maitils_plugin_entry()` ABI major version and SHA-256 checksum
- [ ] Crash recovery: if a plugin crashes during load, Maitils records it in `<plugins_dir>/.crash-guard.json` and quarantines it automatically
