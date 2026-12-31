# Demo Plugin (`example/demo-plugin`)

A minimal, runnable **ABI v5** pure-Rust plugin showing how to build, test, package, and install a Maitils plugin with zero Swift host code.

See the full [Plugin Development Guide](../../docs/plugin-development.md) for architecture details, UI/effect tables, and `PluginBus` documentation.

## What It Demonstrates

- Single C-ABI export (`export_maitils_plugin!`) and stateful `MaitilsPlugin` trait
- Bilingual (`en` / `th`) declarative UI using `Status`, `ActionBar`, `Toggle`, `TextField`, `IntField`, `Picker`, `EditableList`, and `CompactDetail`
- Built-in `HostEffect`s: `ShowToast`, `ShowOverlayList`, `CopyText`, `SetField`, `List*`, `CapabilityAction`, `ResetDefaults`
- Scoped `PluginBus` trigger contract (`example/demo-plugin.ping`) with `on_topic_interest` zero-idle-overhead gating

## Quick Start

```bash
# 1. Run unit tests (warnings treated as errors)
RUSTFLAGS="-D warnings" cargo test -p maitils-plugin-demo

# 2. Build and package .maitilsplugin, tarball, and catalog.json
./examples/demo-plugin/package.sh

# 3. Install straight into Maitils Dev for live testing
./examples/demo-plugin/package.sh --install-dev
```

Alternatively, add `file://<repo>/examples/demo-plugin/dist/catalog.json` as a custom repository URL inside **Maitils Dev → Settings → Plugin Repositories** to test the SHA-256 Store installation flow end-to-end.
