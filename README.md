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
- **Dynamic pure-Rust plugins (`.maitilsplugin`, ABI v2)**: Install/update from SHA-256-verified catalogs with crash-guard quarantine and independent per-plugin SemVer.
- **Live XDG TOML configs**: Every module stores plain TOML under `~/.config/maitils/` and reloads immediately via `DispatchSource` (no polling).
- **Localized & isolated**: Follows macOS Language & Region (`en`, `th`) with a separate `Maitils Dev` build channel.

## Plugins

| Plugin | Version | TL;DR |
| --- | :---: | --- |
| **Workspace Flow** | `0.4.0` | Decoupled macOS Dock profiles + Bunch-style TOML workspaces (Menu Bar auto-hide, Keep Awake, Focus & Screen-Share overrides for Agent Noti/Clipboard, in-process `maitils://` hooks), switcher & Dock menu |
| **Quick Look** | `0.2.1` | Finder previews & thumbnails for Markdown, code, JSON, TOML/YAML, binary plist, archives (`zip`/`rar`/`tar.*`/`zst`), folders & executables |
| **Music Spotlight** | `0.2.0` | Non-OAuth Spotify Now Playing snippet, Spotlight playback controls, and `maitils://music/...` URL controls |
| **URL Hook** | `0.2.0` | Rule-based `WHEN / IF / THEN-ELSE` URL automation triggered by media, app lifecycle, Workspace Flow, power, and AI agent events |
| **Clipboard** | `0.4.0` | Searchable history popup (`⌥V`), always-on FIFO/LIFO sequential paste (`⌥⇧V`), `⌘`-hold reorder & temporary Workspace pause |
| **Super Key** | `0.3.0` | Hold Right Option (or Caps Lock) for `⌃⌥⌘` Super chord; quick-tap for Escape |
| **Layout Typo Fixer** | `0.3.1` | Instant EN QWERTY ↔ TH Kedmanee/Pattachote selected-text conversion (supports mixed EN+TH in Auto mode) |
| **Keep Awake** | `0.4.0` | Native `IOPMAssertion` sleep prevention (indefinite/timed) + optional closed-lid mode with battery/AC guards |
| **Agent Noti** | `0.6.0` | Floating token HUD (oval Pill / Ring with `75%`/`50%`/`25%` + `<10%` Left alerts), Keep Awake while active, and clickable Liquid Glass + sound pings for AI agents |

## Quick Start

Download the latest release (`Maitils-vX.Y.Z-macos-arm64.tar.gz`) from [GitHub Releases](https://github.com/kuranne/maitils/releases), or build locally with **[run](https://github.com/kuranne/run.git)**:

```bash
# Task runner powered by run (https://github.com/kuranne/run.git)
run check --json    # Full Rust + Swift lint, test, build & bundle verify
run build --json    # Build release dist/Maitils.app + plugin catalog
run test --json     # Run Rust & Swift test suites
```

## Documentation

- [Architecture & Config](docs/architecture.md) — Workspace layout, plugin ABI v2, XDG TOML, live reload, migrations
- [Plugin Guide](docs/plugins.md) — Details, defaults, hotkeys, permissions & storage paths for all 9 plugins
- [App Icon & Assets](docs/app-icon.md) — SVGs, Liquid Glass layers, Icon Composer bundle & `actool` build
- [Development & Build](docs/development.md) — [`run`](https://github.com/kuranne/run.git) tasks, Xcode project, signing & TCC notes
- [Contributing & Git Flow](CONTRIBUTING.md) — Branching, commit conventions & release promotion
