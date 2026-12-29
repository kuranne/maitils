<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/icon/maitils-icon-dark.svg">
    <img alt="Maitils icon" src="assets/icon/maitils-icon-light.svg" width="128" height="128">
  </picture>
</p>

# Maitils

A lightweight modular macOS utility host powered by a **Rust core**, **dynamic pure-Rust plugins**, and a native **Apple System Settings** UI — with zero menu bar clutter.

## TL;DR

- **Native macOS 27 Liquid Glass UI**: Single-window host with optional Dock right-click menu; closing the window tears down the UI tree for minimal idle memory.
- **Dynamic pure-Rust plugins (`.maitilsplugin`, ABI v4)**: Scoped `<author>/<plugin>` IDs (`kuranne/*`) communicating over a generic `PluginBus` using declarative manifest contributions (`triggers`, `conditions`, `url_actions`, `automation_actions`, `workspace_overrides`, `services`). Install/update from SHA-256-verified catalogs with crash-guard quarantine and independent per-plugin SemVer.
- **Live XDG TOML configs**: Every module stores plain TOML under `~/.config/maitils/` and reloads immediately via `DispatchSource` (no polling).
- **Localized & isolated**: Follows macOS Language & Region (`en`, `th`) with a separate `Maitils Dev` build channel.

## Plugins

| Plugin | Version | TL;DR |
| --- | :---: | --- |
| **Workspace Flow** (`kuranne/workspace-flow`) | `0.5.0` | Decoupled macOS Dock profiles + Bunch-style TOML workspaces with dynamic manifest-driven plugin overrides, `maitils://kuranne/workspace-flow/...` URLs, switcher & Dock menu |
| **Quick Look** (`kuranne/quicklook`) | `0.3.0` | Finder previews & thumbnails for Markdown, code, JSON, TOML/YAML, binary plist, archives (`zip`/`rar`/`tar.*`/`zst`), folders & executables |
| **Music Spotlight** (`kuranne/music-spotlight`) | `0.3.0` | Non-OAuth Spotify Now Playing snippet, Spotlight playback controls, and `maitils://kuranne/music-spotlight/...` URL actions |
| **Automation** (`kuranne/automation`) | `0.5.0` | Sequential `WHEN / IF / THEN-ELSE` automation engine with 10 step kinds (incl. `sdef` App Commands, URLs, typed plugin actions, apps, files, Shortcuts, notifications, wait, opt-in shell), `system.app.property` conditions, and manual hotkeys/URLs |
| **Menu Action** (`kuranne/menu-action`) | `0.1.0` | Floating fuzzy menu bar command popup (`⌥M`), `⌘C` canonical path copy, per-app Recent items, and `PluginBus` click/checked/enabled hooks for Automation |
| **Menu Bar** (`kuranne/menu-bar`) | `0.1.0` | Ice-style two-section (`Visible \| Hidden`) menu bar hiding with hover reveal, swipe down/up scroll gestures, smart auto re-hide, arrange mode, and Automation/Workspace hooks (zero permissions) |
| **Clipboard** (`kuranne/clipboard`) | `0.5.0` | Searchable history popup (`⌥V`), always-on FIFO/LIFO sequential paste (`⌥⇧V`), `⌘`-hold reorder, temporary pause override & `text.transform` consumer |
| **Super Key** (`kuranne/superkey`) | `0.4.0` | Hold Right Option (or Caps Lock) for `⌃⌥⌘` Super chord; quick-tap for Escape |
| **Layout Typo Fixer** (`kuranne/layout-fixer`) | `0.4.0` | Instant EN QWERTY ↔ TH Kedmanee/Pattachote selected-text conversion (`text.transform` service provider, supports mixed EN+TH in Auto mode) |
| **Keep Awake** (`kuranne/keep-awake`) | `0.5.0` | Native `IOPMAssertion` sleep prevention + closed-lid mode, multi-owner `power.keep_awake` lease provider & `snapshot_stack` workspace override |
| **Agent Noti** (`kuranne/agent-noti`) | `0.7.0` | Floating token HUD + Liquid Glass/sound pings, `power.keep_awake` consumer, triggers/condition publisher & temporary Focus mute override |

## Quick Start

Download the latest release (`Maitils-vX.Y.Z-macos-arm64.tar.gz`) from [GitHub Releases](https://github.com/kuranne/maitils/releases), or build locally with **[run](https://github.com/kuranne/run.git)**:

```bash
# Task runner powered by run (https://github.com/kuranne/run.git)
run check --json    # Full Rust + Swift lint, test, build & bundle verify
run build --json    # Build release dist/Maitils.app + plugin catalog
run test --json     # Run Rust & Swift test suites
```

## Documentation

- [Architecture & Config](docs/architecture.md) — Workspace layout, plugin ABI v4 & `PluginBus`, 2-level XDG TOML, live reload
- [Plugin Guide](docs/plugins.md) — Details, defaults, hotkeys, permissions & storage paths for all 11 plugins
- [App Icon & Assets](docs/app-icon.md) — SVGs, Liquid Glass layers, Icon Composer bundle & `actool` build
- [Development & Build](docs/development.md) — [`run`](https://github.com/kuranne/run.git) tasks, Xcode project, signing & TCC notes
- [Contributing & Git Flow](CONTRIBUTING.md) — Branching, commit conventions & release promotion
