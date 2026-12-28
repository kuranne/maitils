# Plugin Guide

All 9 official plugins ship as pure-Rust `.maitilsplugin` bundles built from `plugins/<id>/` with independent SemVer versions.

## Workspace Flow (`workspace-flow`, `v0.3.0`)

Decoupled **DockFlow-style Dock Profiles** and **Bunch-style TOML Workspaces** so multiple workspaces can reuse any Dock layout (or keep the current one).

- **Categories**: `Productivity`, `Automation`, `System`
- **Dock Profiles**: Captures/applies `persistent-apps`, `persistent-others`, `autohide`, `tilesize`, `orientation`, `magnification`, and `largesize` under `~/.config/maitils/dock-profiles/`. Automatically saves `original.plist` before the first switch and supports adding spacer tiles.
- **Workspaces**: Readable TOML files under `~/.config/maitils/workspaces/<id>.toml` supporting `dock_profile`, `toggle_mode`, `open_apps`, `quit_apps`, `open_urls`, `open_paths`, `on_enter_*`/`on_exit_*` hooks (async `/bin/zsh -lc`), Appearance (`dark_mode`), Desktop icons (`hide_desktop_icons`), Dock `autohide`, Menu Bar auto-hide (`menubar_autohide`: `keep`, `never`, `always`, `fullscreen_only`, `desktop_only`), and **Keep Awake** (`keep_awake`: `keep`, `off`, `on`, `on_closed_lid` with a bounded 3-slot restore stack when returning to `keep` or closing). Managed through an Apple Terminal Profiles-style master-detail UI with **General | Environment | Apps & Hooks** tabs. New workspaces capture the current macOS menu bar setting automatically and restore the previous setting on toggle-off; **Update from Current** also captures the active Keep Awake mode.
- **Triggers**:
  - Searchable floating switcher (`OverlayListController`) with global hotkey.
  - Per-workspace and per-dock hotkeys grouped in a single collapsible dropdown under **Shortcuts**.
  - Spotlight & Shortcuts `AppIntents` (`Switch Workspace`, `Switch Dock`, `Toggle Workspace`, `Restore Original Dock`).
  - URL schemes: `maitils://workspace/<id>[/toggle]`, `maitils://dock/<id|restore>`, and `maitils://switcher` (`maitils-dev://` in Dev channel).
  - Dynamic Dock right-click menu (`Workspace ▸`, `Dock Profile ▸`, `Restore Original Dock`, `Open Switcher…`).
- **HUD Toast**: Click-through Liquid Glass capsule above the Dock on switch (`show_switch_hud`, default `true`).

## Quick Look (`quicklook`, `v0.2.1`)

Sandboxed read-only Finder preview and document-card thumbnail extensions bundled inside `Maitils Extension.app` (`Maitils Dev Extension.app` on Dev).

- **Categories**: `Utilities`
- **Supported formats**: Markdown (pure-CSS `Preview | Code` toggle), source code with light/dark syntax highlighting, JSON, TOML/YAML/config files, binary `.plist` decoding, archives (`zip`, `rar`, `tar.*`, `zst`, magic-byte sniffing, optional macOS AppleDouble filter), folder peek, and executable/binary inspection.
- **Activation**: Enable once in **System Settings → Login Items & Extensions → Quick Look**. Maitils mirrors config into the sandboxed containers and manages registration via `lsregister` and `pluginkit`.

## Music Spotlight (`music-spotlight`, `v0.1.0`)

Non-OAuth Spotify playback controls and Now Playing snippet directly inside macOS Spotlight via `AppIntents` and `CoreSpotlight`.

- **Categories**: `Media`, `Spotlight`
- **Actions**: `Now Playing` (`ShowsSnippetView` with bordered controls), `Play / Pause`, `Next Track`, `Previous Track`, `Toggle Shuffle`, `Toggle Repeat`, `Set Volume` (inline parameter summary), `Copy Track Link`, `Open Music Player`.
- **Permissions**: Automation (Apple Events) only — no OAuth, API keys, or background polling.

## Music Hook (`music-hook`, `v0.5.0`)

Formerly `Music Action` / `Muactln`. Listens to playback state changes via `MediaRemoteAdapter` (event-driven, zero polling) and opens one or more configured URLs simultaneously on play/pause, with optional per-link delays in seconds (`url | 2.5s`).

- **Categories**: `Media`, `Automation`
- **Key features**: Multiple Play/Pause links (`play_links` / `pause_links`, backward compatible with `play_url` / `pause_url`), per-link delay offsets stacked on the base Play/Pause delay, any URL scheme (`shortcuts://`, `https://`, custom app schemes), optional `required_running_apps` watch list, app bundle/name whitelist, and active browser tab domain whitelist (Safari, Chrome, Arc, Brave, Edge, Vivaldi, Opera).
- **Config**: `~/.config/maitils/modules/music-hook.toml` (auto-migrates legacy `music-action.toml`, `muactln.toml`, and `config.toml` without deleting them).

## Clipboard (`clipboard`, `v0.3.0`)

Non-activating floating history popup plus **always-on FIFO/LIFO sequential paste**.

- **Categories**: `Input`, `Productivity`
- **Default hotkeys** (independent of Super Key, configurable in GUI):
  - `⌥V` — Searchable history popup
  - `⌥⇧V` — Sequential paste (FIFO/LIFO)
  - `⌥⇧R` — Clear sequential queue
- **Storage & privacy**: Text inline (default 256 KB cap), file URLs stored by reference (zero copying), images saved under `$XDG_DATA_HOME/maitils/clipboard/blobs/` (default 5 MB cap, cleaned on delete/eviction), ignores concealed/transient pasteboard types and `ignored_apps`.
- **Layout Typo Fixer integration**: When `layout-fixer` is enabled, pressing its configured shortcut (or choosing **Fix Layout** from a row's context menu) while the Clipboard popup is open converts the selected text entry in place — preserving pin state and queue order, and updating the live pasteboard if it still holds that text.
- **Permissions**: Accessibility (for synthetic `⌘V` auto-paste).

## Super Key (`superkey`, `v0.3.0`)

Zero-allocation Rust state machine behind a `CGEventTap` turning one physical key into a modifier chord on hold or a tap key on quick release.

- **Categories**: `Input`, `Productivity`
- **Defaults**: **Right Option (`⌥`)** trigger, **`⌃⌥⌘` Super** chord (`include_shift = false`), **Escape** on quick tap (`250ms`). Optional **Caps Lock** trigger remaps Caps Lock → F18 via `hidutil` while active and restores on disable/exit.
- **Permissions**: Accessibility.

## Layout Typo Fixer (`layout-fixer`, `v0.3.1`)

Fixes text typed in the wrong keyboard layout (e.g. `l;ylfu ↔ สวัสดี`) supporting EN QWERTY ↔ TH Kedmanee/Pattachote, with mixed EN+TH per-segment conversion in `Auto` mode and optional input-source switching. Also works inside the Clipboard popup using the same shortcut to convert the selected text entry in place.

- **Categories**: `Input`, `Productivity`
- **Permissions**: Accessibility (copy/replace selected text via `⌘C` / `⌘V`).

## Keep Awake (`keep-awake`, `v0.4.0`)

Prevents macOS from sleeping indefinitely or for a configured duration using native `IOPMAssertion` power assertions, plus optional **Closed-Lid Mode** (`pmset -a disablesleep 1/0`) so a MacBook keeps running with the lid closed.

- **Categories**: `System`, `Power`
- **Closed-Lid Safety**: Event-driven `IOKit.ps` monitoring with configurable low-battery auto-stop (default `20%`, turns Keep Awake off completely), optional **AC Power Only** pause/resume, and crash recovery marker restoration on startup.
- **Authorization**: Uses macOS Admin Prompt immediately, with an optional one-click `visudo`-validated `/etc/sudoers.d/maitils-pmset` rule scoped solely to `/usr/bin/pmset -a disablesleep 0/1` (removable in one click) so timers, low-battery cutoff, and quit restore sleep silently.
- **URL Scheme**: Opt-in **Allow URL Scheme Triggers** enables `maitils://keep-awake/on|off|toggle|closed-lid` (`maitils-dev://` on Dev) independently of Workspace Flow.

## Agent Noti (`agent-noti`, `v0.5.0`)

Combines a floating token usage HUD (Liquid Glass oval Pill default or circular Ring) with clickable Liquid Glass + optional sound pings when local AI agents finish, wait for input/approval, or hit an error.

- **Categories**: `AI`, `Developer`
- **Data sources**: Incrementally watches local Antigravity, Claude Code, and Codex JSONL logs plus `~/.cache/maitils/agent-noti.json` (with non-destructive fallback to legacy `agent-meter.toml` / `agent-meter.json`, no API keys or network calls).
- **Left-mode alerts**: In `% Left` and `Tokens Left` modes, the HUD always pops up below `10%` remaining and when crossing enabled milestone checkpoints (`75%`, `50%`, `25%`). `Active Burn` mode remains always-on per update.
- **Independent controls**: Toggle Token HUD, Ping HUD (Notch or Dock), Sound, and background-only suppression separately.
