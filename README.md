<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon/maitils-icon-dark.svg">
    <img alt="Maitils icon" src="assets/icon/maitils-icon-light.svg" width="128" height="128">
  </picture>
</p>

<h1 align="center">Maitils</h1>

<p align="center">
  <strong>A lightweight, modular macOS utility host powered by a Rust core and dynamic pure-Rust plugins.</strong><br>
  Native Apple System Settings UI &middot; Zero menu bar clutter &middot; Zero idle overhead
</p>

<p align="center">
  <a href="https://github.com/kuranne/maitils/releases"><img alt="GitHub Release" src="https://img.shields.io/github/v/release/kuranne/maitils?display_name=tag&style=flat-square&color=0a84ff"></a>
  <a href="https://github.com/kuranne/maitils/actions/workflows/ci.yml"><img alt="CI Status" src="https://img.shields.io/github/actions/workflow/status/kuranne/maitils/ci.yml?branch=dev&style=flat-square&label=CI"></a>
  <img alt="Platform" src="https://img.shields.io/badge/macOS-27.0%2B%20(Apple%20Silicon)-000000?style=flat-square&logo=apple&logoColor=white">
  <img alt="Plugin ABI" src="https://img.shields.io/badge/Plugin%20ABI-v5%20(Pure%20Rust)-dea584?style=flat-square&logo=rust&logoColor=white">
  <a href="#license"><img alt="License" src="https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-blue?style=flat-square"></a>
</p>

<p align="center">
  <a href="#showcase">Showcase</a> &middot;
  <a href="#why-maitils">Why Maitils</a> &middot;
  <a href="#supported-platforms--permissions">Compatibility</a> &middot;
  <a href="#installation">Installation</a> &middot;
  <a href="#official-plugins">Plugins</a> &middot;
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

---

## Showcase

### Command Palette

One unified Liquid Glass launcher (`⌥Space`) that dynamically indexes installed `PluginBus` actions, host controls, macOS apps, menu items (`>`), and clipboard history (`cb `) — with zero hardcoding. Choose between two presentation modes sharing the same pure-Rust fuzzy/frecency core:

- **`Glass Stage`** *(floating center, zero permissions)* — Detached Liquid Glass search card with an 8-column customizable `palette.widget` strip above it.
- **`Desktop Curtain`** *(2× notch pull-down, optional Screen Recording)* — Single-frame `ScreenCaptureKit` snapshot slides down over `#000000` revealing a 16-cell widget bar flanking the centered search pill under the notch.
- **Widgets & Instant Answers** — Drag, resize (`1–8u`), add (`+`), or remove (`×`) plugin widgets while holding `⌘`; live `8u` `result_card` hero cards unify built-in calculator/unit conversion with `Layout Typo Fixer` (`l;ylfu → สวัสดี`) and `Keep Awake` (`awake 45m`). Navigate fast with **`⌘1–9`**, inline **`Tab`** argument chips, and the **`⌘K`** Action Drawer.

### Automation + Workspace Flow + WallpaperMachine.app

Chain event-driven **`WHEN / IF / THEN-ELSE`** rules across installed plugins with decoupled **Dock Profiles**, **Bunch-style TOML Workspaces**, and external macOS apps such as **[WallpaperMachine.app](https://github.com/MMFoundation/WallpaperMachine)**. A single trigger (media playback via `MediaRemoteAdapter`, app launch/focus, power state, hotkey, or Apple Shortcut) can switch workspaces, adjust your Dock and Menu Bar, trigger live wallpaper changes in WallpaperMachine.app via URL hooks or `sdef` App Commands, and temporarily mute or pause other plugins — then cleanly restore everything when you leave.

<p align="center">
  <img src="assets/demos/automation-workspace.gif" alt="Maitils Automation and Workspace Flow demo" width="760">
</p>

### Quick Look

Instant, sandboxed, read-only Finder previews and document thumbnails for formats macOS leaves out — inspect **RAR5 / ZIP / TAR / ZST archives** with compression ratios, toggle **Markdown (`Preview | Code`)**, highlight source code, decode binary `.plist` files, and peek inside folders or executables right from `Space`.

<p align="center">
  <img src="assets/demos/quicklook.gif" alt="Maitils Quick Look Finder archive preview demo" width="760">
</p>

---

## Why Maitils?

Most macOS power-user setups end up running a dozen separate background apps — each burning RAM, duplicating hotkeys, and crowding the menu bar. Maitils consolidates them into one lean native host:

- **Native macOS 27 Liquid Glass UI**: Single-window host styled after Apple System Settings. Closing the window tears down the Settings view tree and hides from the Dock by default (with an optional Dock right-click menu).
- **Dynamic Pure-Rust Plugins (`PluginBus`, ABI v5)**: Every plugin compiles to an independent `.maitilsplugin` bundle with its own SemVer and SHA-256 verification. Plugins declare `triggers`, `conditions`, `url_actions`, `automation_actions`, `workspace_overrides`, and `services` in their manifest — composing dynamically at runtime without hardcoding each other.
- **Zero Idle Overhead**: Built on event-driven OS primitives (`NSWorkspace`, `DispatchSource`, `IOKit.ps`, `CGEventTap`). Disabled plugins immediately release all listeners, timers, assertions, and helpers; crash-guard quarantine isolates misbehaving plugins automatically.
- **Plain XDG TOML & Live Reload**: Human-readable configs live in `~/.config/maitils/` and hot-reload on save from either the UI or your editor. Localized for English & Thai (`en`, `th`), with an isolated `Maitils Dev` channel.

---

## Supported Platforms & Permissions

### Platform Support

| Platform | Architecture | Minimum Version | Status |
| --- | --- | --- | --- |
| **macOS** | Apple Silicon (`arm64`) | macOS 27.0+ | **Supported** (SwiftUI/AppKit + Rust core) |
| **Windows** | `x86_64` / `arm64` | Windows 11 | Planned (C# .NET + `maitils_ffi.dll`) |
| **Linux** | `x86_64` / `arm64` | Wayland / X11 | Planned (Native Rust + `maitils-core`) |

### macOS Permissions (Opt-In per Plugin)

Maitils requests **zero permissions out of the box**. You only grant permissions required by the specific plugins you choose to enable:

| Permission | Used By | Purpose |
| --- | --- | --- |
| **None** | Host App, `Command Palette` (`Glass Stage`), `Audio Router`, `Drop Shelf`, `Menu Bar`, `Keep Awake` (standard), `Agent Noti` | Runs with zero privacy prompts |
| **Quick Look Extension** | `Quick Look` | One-time toggle in **System Settings → Login Items & Extensions → Quick Look** |
| **Screen Recording** | `Screen OCR & QR`, `Command Palette` (`Desktop Curtain` pull-down, optional) | In-process `ScreenCaptureKit` capture (OCR Clipboard/file scans and `Glass Stage` need no permission) |
| **Accessibility** | `Clipboard`, `Super Key`, `Layout Typo Fixer`, `Menu Action`, `Window Layout`, `Workspace Flow` (Dock/Menu Bar toggles) | `CGEventTap` hotkeys, synthetic `⌘V` auto-paste, `AXUIElement` window layout & `AXMenuBar` scanning |
| **Automation (Apple Events)** | `Automation` (`sdef` App Commands & browser domain) | Non-OAuth app control & scriptable property queries |
| **Admin / Scoped `sudoers`** *(optional)* | `Keep Awake` (Closed-Lid Mode only) | Runs `/usr/bin/pmset -a disablesleep 0/1` with automatic crash & low-battery recovery |

---

## Installation

### Option 1: Homebrew (Recommended)

```bash
brew install --cask kuranne/tap/maitils
# Required on first install while releases are ad-hoc signed:
xattr -dr com.apple.quarantine /Applications/Maitils.app
```

To upgrade later (or use **Maitils → Check for Updates…** in-app with SHA-256 verification and **Update All Plugins**):

```bash
brew upgrade --cask maitils
```

### Option 2: Pre-built Release (`.dmg` / `.tar.gz`)

1. Download the latest `Maitils-vX.Y.Z-macos-arm64.dmg` or `Maitils-vX.Y.Z-macos-arm64.tar.gz` from [**GitHub Releases**](https://github.com/kuranne/maitils/releases).
2. Extract and move `Maitils.app` into `/Applications/`:

```bash
tar -xzf Maitils-v*-macos-arm64.tar.gz
mv Maitils.app /Applications/
```

3. Remove macOS Gatekeeper quarantine before first launch:

```bash
xattr -dr com.apple.quarantine /Applications/Maitils.app
open /Applications/Maitils.app
```

> [!NOTE]
> **Gatekeeper & Accessibility**: GitHub Release builds are not yet notarized with an Apple Developer ID, so running `xattr -dr com.apple.quarantine /Applications/Maitils.app` is required on first install for both Homebrew and manual downloads. If you update an ad-hoc/unsigned build later, macOS may require re-toggling Maitils in **System Settings → Privacy & Security → Accessibility**.

4. Open Maitils and visit the **Store** tab to install any of the 16 official plugins with one click (verified via SHA-256 checksums).

### Option 3: Build from Source

**Prerequisites**: macOS 27.0+ (Apple Silicon), Xcode / Command Line Tools (Swift 6), and [Rust stable](https://rustup.rs/).

```bash
git clone https://github.com/kuranne/maitils.git
cd maitils

# 1. Build the Rust core static library
cargo build --release -p maitils-ffi

# 2. Build Maitils.app and the local plugin catalog into dist/
./platforms/macos/scripts/build-app.sh release prod

# 3. Launch (or copy dist/Maitils.app to /Applications/)
open dist/Maitils.app
```

> [!TIP]
> **Isolated dev builds**: Use `./platforms/macos/scripts/build-app.sh release dev` to build `dist/Maitils Dev.app` with separate config (`~/.config/maitils-dev/`), plugins, and `maitils-dev://` URL scheme.
> If you use [**run**](https://github.com/kuranne/run.git), `Run.toml` also provides `run check --json`, `run build --json`, and `run test --json`.

---

## Official Plugins

All 16 official plugins live under `plugins/` as standalone pure-Rust crates (ABI v5) and can be installed, updated, or removed independently from the in-app **Store**. See the [Plugin Guide](docs/plugins.md) for defaults, hotkeys, URL schemes, and storage paths.

| Category | Plugin | Version | Highlights |
| --- | --- | :---: | --- |
| **Automation** | **Automation** (`kuranne/automation`) | `0.5.0` | Sequential `WHEN / IF / THEN-ELSE` engine with 10 step kinds (`sdef` App Commands, typed plugin actions, URLs, apps, files, Shortcuts, notify, wait, opt-in shell), `system.app.property` conditions, grouped expressions `1 & (2 \| 3)`, and Apple Shortcuts trigger |
| **Productivity** | **Command Palette** (`kuranne/command-palette`) | `0.1.0` | Unified Liquid Glass palette (`⌥Space`) with `Glass Stage` & `Desktop Curtain` (2× notch pull-down), customizable 8/16-cell widgets (`1–8u`), live `8u` `result_card` answers, `⌘K` Action Drawer, `⌘1–9` quick run, `PluginBus` dynamic search (`>`, `cb `), inline `Tab` arg chips & calculator/unit converter |
| **Productivity** | **Workspace Flow** (`kuranne/workspace-flow`) | `0.5.0` | Decoupled Dock Profiles + Bunch-style TOML Workspaces, dynamic manifest-driven `[plugin_overrides]`, switcher HUD, Dock right-click menu, Apple Shortcuts, and `maitils://` URLs |
| **Productivity** | **Menu Action** (`kuranne/menu-action`) | `0.1.0` | Floating fuzzy menu bar command popup (`⌥M`), `⌘C` canonical path copy, per-app Recent items, and `PluginBus` click / checked / enabled hooks |
| **Productivity** | **Window Layout** (`kuranne/window-layout`) | `0.1.0` | Window snapping/tiling (18 presets, `50→66→33%` cycling), multi-display saved layouts keyed by Display UUID, live Workspace Flow restore & `AXUIElement` palette (`⌥W`) |
| **Productivity** | **Drop Shelf** (`kuranne/drop-shelf`) | `0.1.0` | Dropover-style floating Liquid Glass shelf (`⌥S` or shake-while-dragging) with image thumbnails, Quick Look (`Space`), real-file export (`.txt`/`.png`/`.webloc`) & Clipboard bridge |
| **Utilities** | **Screen OCR & QR** (`kuranne/screen-ocr`) | `0.1.0` | Offline Thai/English Vision OCR & QR/barcode decoder (`⌥⇧O`) using in-process `ScreenCaptureKit` with 120Hz multi-display crosshair overlay |
| **Audio** | **Audio Router** (`kuranne/audio-router`) | `0.1.0` | Event-driven CoreAudio router (`⌥A`), Bluetooth HFP Mic Guard priority list, global mic mute (`⌥⇧M`) & Workspace Flow `dynamic_source` overrides |
| **Utilities** | **Quick Look** (`kuranne/quicklook`) | `0.3.0` | Sandboxed Finder previews & thumbnails for Markdown, code, JSON, TOML/YAML, binary `.plist`, archives (`zip`/`rar`/`tar.*`/`zst`), folders & executables |
| **System** | **App Uninstaller** (`kuranne/app-uninstaller`) | `0.1.0` | Revo-style 3-step Wizard (`⌥⌘U`), Homebrew Cask two-stage cleanup (`no --zap`), Safe/Moderate/Advanced residual scan, App Reset, Orphan Leftover Scanner, opt-in Trash Watcher & Markdown/JSON reports |
| **System** | **Menu Bar** (`kuranne/menu-bar`) | `0.1.0` | Native macOS 27 menu bar hiding behind a single arrow (`MenuBarClientCore` allowlist) with hover reveal, swipe down/up gestures, smart auto re-hide, and Automation/Workspace hooks (zero permissions) |
| **System** | **Keep Awake** (`kuranne/keep-awake`) | `0.5.0` | Native `IOPMAssertion` sleep prevention + Closed-Lid Mode with low-battery auto-stop, multi-owner `power.keep_awake` lease service & `snapshot_stack` workspace override |
| **Input** | **Clipboard** (`kuranne/clipboard`) | `0.5.0` | Searchable floating popup (`⌥V`), always-on FIFO/LIFO sequential paste (`⌥⇧V`), `⌘`-hold reorder, direct real-file drag-out, screen-share pause override & inline `text.transform` integration |
| **Input** | **Super Key** (`kuranne/superkey`) | `0.4.0` | Zero-allocation Rust `CGEventTap` state machine: hold Right Option (or Caps Lock) for `⌃⌥⌘` Super chord; quick-tap for Escape |
| **Input** | **Layout Typo Fixer** (`kuranne/layout-fixer`) | `0.4.0` | Instant EN QWERTY ↔ TH Kedmanee/Pattachote text conversion (mixed EN+TH Auto mode) + `text.transform` service provider for Clipboard |
| **AI** | **Agent Noti** (`kuranne/agent-noti`) | `0.7.0` | Floating token HUD (Antigravity, Claude Code, Codex local JSONL logs) + Liquid Glass/sound pings, `power.keep_awake` consumer & Focus mute override |

---

## Documentation

- [Architecture & Configuration](docs/architecture.md) — Workspace layout, ABI v5 & `PluginBus`, 2-level XDG TOML, live reload
- [Plugin Guide](docs/plugins.md) — Detailed reference, hotkeys, permissions & storage paths for all 16 plugins
- [Plugin Development Guide](docs/plugin-development.md) — Build, test & package ABI v5 plugins (see `examples/demo-plugin/`)
- [Development & Build](docs/development.md) — Manual build commands, Xcode project, signing, `AppIntents` & TCC notes
- [App Icon & Assets](docs/app-icon.md) — SVGs, Liquid Glass layers, Icon Composer bundle & `actool` pipeline
- [Contributing](CONTRIBUTING.md) — Fork workflow, coding standards, plugin authoring & release promotion
- [Security Policy](SECURITY.md) — Vulnerability reporting & plugin/automation trust model
- [Code of Conduct](CODE_OF_CONDUCT.md) — Community standards

---

## License

Maitils is dual-licensed under either of the following, at your option:

- **MIT License** ([LICENSE-MIT](LICENSE-MIT))
- **Apache License, Version 2.0** ([LICENSE-APACHE](LICENSE-APACHE))

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Maitils by you, as defined in the Apache-2.0 license, shall be dual-licensed as above, without any additional terms or conditions.
