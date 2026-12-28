# Plugin Guide

All 9 official plugins ship as pure-Rust `.maitilsplugin` bundles built from `plugins/<id>/` with independent SemVer versions.

## Workspace Flow (`workspace-flow`, `v0.4.0`)

Decoupled **DockFlow-style Dock Profiles** and **Bunch-style TOML Workspaces** so multiple workspaces can reuse any Dock layout (or keep the current one).

- **Categories**: `Productivity`, `Automation`, `System`
- **Dock Profiles**: Captures/applies `persistent-apps`, `persistent-others`, `autohide`, `tilesize`, `orientation`, `magnification`, and `largesize` under `~/.config/maitils/dock-profiles/`. Automatically saves `original.plist` before the first switch and supports adding spacer tiles.
- **Workspaces**: Readable TOML files under `~/.config/maitils/workspaces/<id>.toml` supporting `dock_profile`, `toggle_mode`, `open_apps`, `quit_apps`, `open_urls`, `open_paths`, `on_enter_*`/`on_exit_*` hooks (async `/bin/zsh -lc`; internal `maitils://music/...` and `maitils://keep-awake/...` URLs dispatch in-process without enabling external URL gates), Appearance (`dark_mode`), Desktop icons (`hide_desktop_icons`), Dock `autohide`, Menu Bar auto-hide (`menubar_autohide`: `keep`, `never`, `always`, `fullscreen_only`, `desktop_only`), **Keep Awake** (`keep_awake`: `keep`, `off`, `on`, `on_closed_lid` with a bounded 3-slot restore stack), and **Focus & Screen-Share Mode** (`agent_noti`: `keep` | `mute_sound` | `mute`, `clipboard_capture`: `keep` | `pause` — temporary in-memory overrides restored automatically on exit). Managed through an Apple Terminal Profiles-style master-detail UI with **General | Environment | Apps & Hooks** tabs. New workspaces capture the current macOS menu bar setting automatically and restore the previous setting on toggle-off; **Update from Current** also captures the active Keep Awake mode while preserving Focus & Screen-Share overrides.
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

## Music Spotlight (`music-spotlight`, `v0.2.0`)

Non-OAuth Spotify playback controls and Now Playing snippet directly inside macOS Spotlight via `AppIntents` and `CoreSpotlight`, plus lightweight URL scheme controls.

- **Categories**: `Media`, `Spotlight`
- **Actions**: `Now Playing` (`ShowsSnippetView` with bordered controls), `Play / Pause`, `Next Track`, `Previous Track`, `Toggle Shuffle`, `Toggle Repeat`, `Set Volume` (inline parameter summary), `Copy Track Link`, `Open Music Player`.
- **URL Scheme**: `maitils://music/play`, `pause`, `toggle`, `next`, `previous`, and `volume/<0-100>` (`maitils-dev://` on Dev). Always works in-process from `Workspace Flow` and `URL Hook`; external calls require opting into **Allow External URL Scheme Triggers** (off by default).
- **Permissions**: Automation (Apple Events) only — no OAuth, API keys, or background polling.

## URL Hook (`url-hook`, `v0.2.0`)

Replaces `Music Hook` (`music-hook`) with a general-purpose, event-driven **`WHEN / IF / THEN-ELSE`** URL automation engine (`url-hook.toml`) managed through an Apple Terminal Profiles-style master-detail UI.

- **Categories**: `Automation`, `Media`, `Productivity`
- **Triggers (zero idle overhead)**:
  - **Media**: `media_play`, `media_pause` (starts `MediaRemoteAdapter` **only** when an enabled rule uses Media triggers/conditions).
  - **App Lifecycle**: `app_launch`, `app_quit`, `app_focus` (`NSWorkspace` notifications).
  - **Workspace Flow**: `workspace_enter`, `workspace_exit`, `dock_switch` (internal notifications).
  - **Power**: `power_ac`, `power_battery`, `system_wake` (`IOKit.ps` run-loop source started lazily).
  - **AI Agents (`Agent Noti`)**: `agent_active`, `agent_completed`, `agent_needs_input`, `agent_error` (subscribes lazily to `Agent Noti` events with optional source filter such as `antigravity`, `claude`, or `codex`).
- **Conditions (`match_mode`: `all` | `any`, supports `is` / `is not`)**: `app_running`, `frontmost_app`, `media_playing`, `browser_domain` (queried lazily via AppleScript), `active_workspace`, `on_ac_power`, `agent_active`.
- **Actions & Safety**: Separate `then_links` and `else_links` with staggered per-link delays (`url | 1.5s`), in-process `maitils://` dispatch (`workspace`, `dock`, `keep-awake`) guarded by `max_loop_depth` (default `2`) and per-rule `cooldown_ms` (default `400`).
- **Migration**: Auto-migrates legacy `music-hook.toml`, `music-action.toml`, or `muactln.toml` into `Music Play` / `Music Pause` rules without deleting legacy files.

## Clipboard (`clipboard`, `v0.4.0`)

Non-activating floating history popup plus **always-on FIFO/LIFO sequential paste**.

- **Categories**: `Input`, `Productivity`
- **Default hotkeys** (independent of Super Key, configurable in GUI):
  - `⌥V` — Searchable history popup
  - `⌥⇧V` — Sequential paste (FIFO/LIFO)
  - `⌥⇧R` — Clear sequential queue
- **Storage & privacy**: Text inline (default 256 KB cap), file URLs stored by reference (zero copying), images saved under `$XDG_DATA_HOME/maitils/clipboard/blobs/` (default 5 MB cap, cleaned on delete/eviction), ignores concealed/transient pasteboard types and `ignored_apps`.
- **Focus & Screen-Share pause**: Workspaces with `clipboard_capture = "pause"` temporarily halt recording in memory (hiding the popup and advancing `changeCount` on resume so items copied during screen-share are never captured) without modifying `clipboard.toml`.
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

## Agent Noti (`agent-noti`, `v0.6.0`)

Combines a floating token usage HUD (Liquid Glass oval Pill default or circular Ring) with clickable Liquid Glass + optional sound pings when local AI agents finish, wait for input/approval, or hit an error.

- **Categories**: `AI`, `Developer`
- **Data sources**: Incrementally watches local Antigravity, Claude Code, and Codex JSONL logs plus `~/.cache/maitils/agent-noti.json` (with non-destructive fallback to legacy `agent-meter.toml` / `agent-meter.json`, no API keys or network calls).
- **Left-mode alerts**: In `% Left` and `Tokens Left` modes, the HUD always pops up below `10%` remaining and when crossing enabled milestone checkpoints (`75%`, `50%`, `25%`). `Active Burn` mode remains always-on per update.
- **Keep Awake integration**: Optionally keeps the Mac awake while an agent is actively consuming tokens, with configurable idle release timeout (`keep_awake_idle_minutes`, default `5`, `1..60`) and optional **Closed-Lid Mode**. Automatically releases or restores only when `Agent Noti` acquired or upgraded Keep Awake (never turns off a manual user toggle).
- **Independent controls**: Toggle Token HUD, Ping HUD (Notch or Dock), Sound, Keep Awake integration, and background-only suppression separately.
