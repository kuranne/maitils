# Plugin Guide

All 16 official plugins ship as pure-Rust `.maitilsplugin` bundles (ABI v5) built from `plugins/<id>/` with scoped `kuranne/<id>` identifiers, independent SemVer versions, stateful `MaitilsPlugin` instances exporting `maitils_plugin_entry()`, generic `[[contracts]]` registered on the Rust Neutral `PluginBus`, Open Capability-ID UI/effect envelopes, and 2-level storage (`modules/kuranne/<id>.toml`, `plugins/kuranne/<id>.maitilsplugin`).

## Command Palette (`kuranne/command-palette`, `v0.1.0`)

Optional host-level **Unified Command Palette** packaged as a standalone Store plugin (`modules/kuranne/command-palette.toml`) so Raycast/Alfred users never carry unused UI or hotkeys.

- **Categories**: `Productivity`, `Utilities`, `System`
- **Launcher & Shortcut**: `⌥Space` (customizable in **Shortcuts**) + Apple Spotlight `Open Command Palette` (slot **9/10**).
- **Engine (Pure Rust)**: Subsequence/acronym fuzzy matcher, exponential-decay frecency (`~/.local/share/maitils/palette-frecency.json`), prefix routing (`@` apps, `:` plugin actions, `>` live app menus via `palette.provider`, `cb ` live clipboard history via `palette.provider`, `=` calc), math evaluator, and unit converter (`256 MB to GB`, `100 C to F`, etc.).
- **Presentation Modes**: **Glass Stage** (default `.nonactivatingPanel` floating Liquid Glass + detached `palette.widget` strip inside a single `GlassEffectContainer`) and opt-in **Desktop Curtain** (2× notch pull-down ≈ 72–76pt using single-shot `SCScreenshotManager.captureImage` with zero persistent stream; auto-falls back to Glass Stage on non-notch external displays unless enabled, or to a zero-permission black Top Bezel Curtain without Screen Recording).
- **Extensible Widgets & `⌘K` Action Drawer**: Consumes `palette.widget` (`maitils.widget.{tile,meter,action_strip,key_value,result_card}/1`). Grid widgets (`8` cells in **Glass Stage**, `16` cells in **Desktop Curtain** across the notch) support `1–8u` resizing, drag-to-move, `⌘`-hold red `×` removal, and `+` insertion. Live `8u` **`result_card`** hero widgets (`query_widget`, `⌘↵`) let plugins like `layout-fixer` (`l;ylfu → สวัสดี` / `fix …`) and `keep-awake` (`awake 45m`) render instant-answer cards alongside the built-in Calculator. Press **`⌘K`** on any result for secondary actions (Apps: Reveal / Copy Path / Uninstall in `kuranne/app-uninstaller`; Actions: Run / Copy `maitils://` URL / Open Plugin Settings) or **`⌘1–9`** to quick-run.
- **Zero-Hardcoding Sources**: `PluginBus` automation actions & live `dynamic_source` options (with `Tab` inline argument chips), live `palette.provider` plugins, Maitils host controls (enable/disable/open settings/reload/updates), and installed macOS apps.
- **Contributions**: Service provider `palette.command`, automation action `open_palette`, URL actions `maitils://kuranne/command-palette/open|toggle|search/<query>` (gated by opt-in `allow_url_triggers = false`).

## App Uninstaller (`kuranne/app-uninstaller`, `v0.1.0`)

Revo-style macOS app uninstaller with **Homebrew Cask two-stage cleanup**, 3-level residual scanning, **App Reset**, **Orphan Leftover Scanner**, opt-in **Trash Watcher**, and exportable Markdown/JSON reports (`modules/kuranne/app-uninstaller.toml`).

- **Categories**: `System`, `Utilities`, `Maintenance`
- **Dedicated Window**: `⌥⌘U` (customizable in **Shortcuts**) opens a unified `Uninstall` (3-step Wizard: Select App → Scan & Review → Summary) | `Orphans` window (`min 780×540`).
- **Homebrew Two-Stage Compatibility**: Parses `brew info --cask --json=v2 --installed` (supporting `.app` and `.pkg` casks). Stage 1 runs `brew uninstall --cask <token>` **without** `--zap`; Stage 2 lets you review and selectively remove residuals, `zap` paths (`zap.script` is never auto-executed), and `pkgutil` receipts.
- **Safety & Permissions**: Protects macOS system/Apple apps, Maitils itself, and user-pinned `protected_apps`. Defaults to Move to Trash (Permanent Delete opt-in), quits running apps/unloads `LaunchAgents`, flushes `cfprefsd` after `.plist` deletion, and uses a single on-demand macOS Admin prompt strictly for user-checked root-owned `/Library` items. Zero permissions out of the box (optional Full Disk Access only for `~/.Trash` watcher or TCC-protected folders).
- **Contributions**: Service provider `uninstaller.app`, triggers (`kuranne/app-uninstaller.app.uninstalled`, `.app.reset`, `.orphans.cleaned`), automation actions (`open_uninstaller`, `open_orphans`, `inspect_app`), and URL actions `maitils://kuranne/app-uninstaller/open|orphans|inspect/<path>` (gated by opt-in `allow_url_triggers = false`).

## Workspace Flow (`kuranne/workspace-flow`, `v0.5.0`)

Decoupled **DockFlow-style Dock Profiles** and **Bunch-style TOML Workspaces** so multiple workspaces can reuse any Dock layout (or keep the current one).

- **Categories**: `Productivity`, `Automation`, `System`
- **Dock Profiles**: Captures/applies `persistent-apps`, `persistent-others`, `autohide`, `tilesize`, `orientation`, `magnification`, and `largesize` under `~/.config/maitils/dock-profiles/`. Automatically saves `original.plist` before the first switch and supports adding spacer tiles.
- **Workspaces**: Readable TOML files under `~/.config/maitils/workspaces/<id>.toml` supporting `dock_profile`, `toggle_mode`, `open_apps`, `quit_apps`, `open_urls`, `open_paths`, `on_enter_*`/`on_exit_*` hooks (async `/bin/zsh -lc`; internal `maitils://<author>/<plugin>/...` URLs dispatch in-process via `PluginBus` without enabling external URL gates), OS environment toggles (`dark_mode`, `hide_desktop_icons`, `dock_autohide`, `menubar_autohide`), and dynamic `[plugin_overrides]` populated automatically from installed plugins' `workspace_overrides` manifests (supporting both `temporary` in-memory overrides and bounded 3-slot `snapshot_stack` restores). Managed through an Apple Terminal Profiles-style master-detail UI with **General | Environment | Apps & Hooks** tabs and an **Insert Plugin Action…** menu.
- **Contributions**: Exports triggers (`kuranne/workspace-flow.enter`, `.exit`, `.dock.switch`), condition (`kuranne/workspace-flow.active`), and URL actions (`enter`, `toggle`, `dock`, `switcher`).
- **Triggers**:
  - Searchable floating switcher (`OverlayListController`) with global hotkey.
  - Per-workspace and per-dock hotkeys grouped in a single collapsible dropdown under **Shortcuts**.
  - Spotlight & Shortcuts `AppIntents` (`Switch Workspace`, `Switch Dock`, `Toggle Workspace`, `Restore Original Dock`).
  - URL schemes: `maitils://kuranne/workspace-flow/enter/<id>[/toggle]`, `toggle/<id>`, `dock/<id|restore>`, and `switcher` (`maitils-dev://` in Dev channel).
  - Dynamic Dock right-click menu (`Workspace ▸`, `Dock Profile ▸`, `Restore Original Dock`, `Open Switcher…`).
- **HUD Toast**: Click-through Liquid Glass capsule above the Dock on switch (`show_switch_hud`, default `true`).

## Quick Look (`kuranne/quicklook`, `v0.3.0`)

Sandboxed read-only Finder preview and document-card thumbnail extensions bundled inside `Maitils Extension.app` (`Maitils Dev Extension.app` on Dev).

- **Categories**: `Utilities`
- **Supported formats**: Markdown (pure-CSS `Preview | Code` toggle), source code with light/dark syntax highlighting, JSON, TOML/YAML/config files, binary `.plist` decoding, archives (`zip`, `rar`, `tar.*`, `zst`, magic-byte sniffing, optional macOS AppleDouble filter), folder peek, and executable/binary inspection.
- **Activation**: Enable once in **System Settings → Login Items & Extensions → Quick Look**. Maitils mirrors config into the sandboxed containers and manages registration via `lsregister` and `pluginkit`.

## Automation (`kuranne/automation`, `v0.5.0`)

General-purpose, sequential **`WHEN / IF / THEN-ELSE`** automation engine (`modules/kuranne/automation.toml`) managed through an Apple Terminal Profiles-style master-detail UI with ordered Action Cards.

- **Categories**: `Automation`, `Media`, `Productivity`
- **Built-in OS & Manual Triggers (zero idle overhead)**:
  - **Manual**: `system.manual` (per-rule global hotkey in **Shortcuts**, Run button, Apple Shortcuts / Spotlight **`Run Automation Rule`** manual trigger, and opt-in `maitils://kuranne/automation/run/<id>`).
  - **Media**: `system.media.play`, `system.media.pause` (starts `MediaRemoteAdapter` **only** when an enabled rule uses Media triggers/conditions).
  - **App Lifecycle**: `system.app.launch`, `system.app.quit`, `system.app.focus` (`NSWorkspace` notifications).
  - **Power**: `system.power.ac`, `system.power.battery`, `system.power.wake` (`IOKit.ps` run-loop source started lazily).
- **Plugin Triggers & Conditions**: Discovered dynamically from every installed plugin's manifest via `PluginBus` (`<author>/<plugin>.*`). Supports parameterized conditions (`evaluateCondition(id:value:)`) and lazy interest sets so idle plugins never spin up watchers unless referenced by an enabled rule.
- **Built-in OS Conditions (`match_mode`: `all` | `any` | `expr`, supports `is` / `is not`)**: `system.app.running`, `system.app.frontmost`, `system.media.playing`, `system.browser.domain` (queried lazily via AppleScript / Gecko AX & sessionstore), `system.power.on_ac`, `system.app.property` (dynamic `/usr/bin/sdef` readable application properties, e.g. `com.spotify.client|player state|playing`), and grouped expressions such as `1 & (2 | 3)`.
- **10 Sequential Step Kinds (`then_actions` / `else_actions`)**: `open_url`, `plugin_action` (typed params discovered dynamically via `kuranne/automation.action/1` contracts on the Neutral `PluginBus`), `open_app`, `quit_app`, `app_command` (dynamic `/usr/bin/sdef` commands and writable application properties, allowlist-validated and never auto-launching closed apps), `open_path`, `run_shortcut` (`/usr/bin/shortcuts run`), `notify` (`DockToastController` on Dock or Notch + sound), `wait` (seconds), and `shell` (`/bin/zsh -lc`, opt-in).
- **Execution & Safety**: Sequential async per-rule runner where re-triggering cancels any previous in-flight run. Defaults to continue-with-warning (`stop_on_error = false`). `allow_shell_commands` and `allow_url_triggers` both default to `false`, and `shell` steps are **unconditionally blocked** when triggered from an external URL. Non-destructively migrates legacy `url-hook.toml` (falling back to `music-hook.toml` / `music-action.toml` / `muactln.toml`) without deleting old files.

## Audio Router (`kuranne/audio-router`, `v0.1.0`)

Event-driven CoreAudio HAL router, Bluetooth HFP **Mic Guard**, and global microphone mute (`modules/kuranne/audio-router.toml`). Registers `AudioObjectAddPropertyListenerBlock` listeners only while enabled or subscribed on `PluginBus` (zero polling, zero idle overhead).

- **Categories**: `Audio`, `Productivity`, `Automation`
- **Quick Switcher & Hotkeys** (customizable in **Shortcuts**):
  - `⌥A` — Non-activating floating Audio Switcher (`OverlayListController`) listing speakers, microphones, Mute/Unmute quick action, and Reapply Mic Priority.
  - `⌥⇧M` — Toggle global microphone mute (uses `kAudioDevicePropertyMute` with `kAudioDevicePropertyVolumeScalar = 0.0` fallback and restores original mute/gain automatically on disable, unload, or quit).
- **Mic Guard**: Maintains a drag-reorderable `mic_priority` list and optional `skip_bluetooth_mic` protection. Keeps temporary manual switches from the Quick Switcher until the device disconnects, a higher-priority mic connects, or the user reapplies priority. Explicit Bluetooth entries in `mic_priority` are honored, and Bluetooth mics stay allowed if no other microphone is connected.
- **Contributions**:
  - Triggers: `kuranne/audio-router.{output.changed,input.changed,device.connected,mic.muted,mic.unmuted}`.
  - Conditions: `kuranne/audio-router.{output.is,input.is,mic.muted}`.
  - Automation actions: `set_output`, `set_input` (using live `dynamic_source` device lists), `set_mic_mute`, `toggle_mic_mute`, `set_mic_guard`, `reapply_mic_guard`, `open_switcher`.
  - Workspace Flow overrides: `kuranne/audio-router.{output,input}` (`snapshot_stack` with live `dynamic_source` picker and disconnected-device preservation), `mic_mute` (`temporary`, `keep` | `mute` | `unmute`), `mic_guard` (`temporary`, `keep` | `on` | `off`).
  - URL actions: `maitils://kuranne/audio-router/switcher`, `output/<name-or-uid>`, `input/<name-or-uid>`, `mute`, `unmute`, `toggle-mute`, `reapply-guard` (gated by opt-in `allow_url_triggers = false`).
  - Apple Shortcuts & Spotlight `AppIntents`: `Switch Audio Output`, `Switch Audio Input`, `Toggle Microphone Mute`, `Set Microphone Mute`, `Reapply Mic Guard`.
- **Permissions**: None required.

## Window Layout (`kuranne/window-layout`, `v0.1.0`)

Window snapping/tiling and multi-display saved layout snapshots keyed by Display UUID (`modules/kuranne/window-layout.toml`). Uses macOS `AXUIElement` with temporary `AXEnhancedUserInterface` suspension for Electron/Chromium/Gecko apps and event-driven `CGDisplayRegisterReconfigurationCallback` monitoring (debounced `1.0s`, zero polling).

- **Categories**: `Productivity`, `Utilities`, `Automation`
- **Default Hotkeys** (customizable in **Shortcuts**, with Thirds/Quarters and per-layout slots optional):
  - `⌥W` — Floating Window Layout Palette (`OverlayListController`) listing saved layouts, Capture Current Layout, and all 18 snap presets.
  - `⌃⌥←` / `⌃⌥→` — Left / Right Half (with optional repeated-press cycling `50% → 66% → 33%`).
  - `⌃⌥↑` / `⌃⌥↓` — Top / Bottom Half.
  - `⌃⌥↩` Maximize, `⌃⌥C` Center, `⌃⌥Z` Undo last snap, `⌃⌥⌘←` / `⌃⌥⌘→` Move across displays.
- **Saved Layouts (Master-Detail UI)**: Captures proportional (`0.0–1.0`) window frames per Display UUID (fallback by display index → primary). Supports inline double-click / right-click `Edit` rename, per-window removal, re-capture, configurable `gap_px`/`padding_px`, and optional auto-apply when a display setup reconnects.
- **Contributions**:
  - Triggers: `kuranne/window-layout.layout.applied`, `kuranne/window-layout.display.changed`.
  - Conditions: `kuranne/window-layout.display.external_connected` (`bool`), `display.count` (`2`, `>=2`, `<=1`), `layout.active`.
  - Automation actions: `apply_layout` (`dynamic_source`), `snap_frontmost`, `capture_layout`, `open_palette`.
  - Workspace Flow override: `kuranne/window-layout.layout` (`snapshot_stack` with `dynamic_source` picker and live in-memory window snapshot restore on exit).
  - URL actions: `maitils://kuranne/window-layout/palette`, `snap/<preset>`, `apply/<id>`, `capture/<name>`, `undo` (gated by opt-in `allow_url_triggers = false`).
  - Apple Shortcuts & Spotlight `AppIntents`: `Apply Window Layout`, `Snap Frontmost Window`, `Capture Window Layout`, `Undo Window Snap`.
- **Permissions**: Accessibility.

## Screen OCR & QR (`kuranne/screen-ocr`, `v0.1.0`)

Offline Thai/English text recognition and QR/barcode decoding powered by Apple Vision (`VNRecognizeTextRequest` + `VNDetectBarcodesRequest`) and in-process `ScreenCaptureKit` (`SCScreenshotManager`) with a native multi-display crosshair overlay (`modules/kuranne/screen-ocr.toml`). Zero subprocesses, zero temporary files on disk, and zero idle overhead.

- **Categories**: `Utilities`, `Productivity`, `Automation`
- **Features**:
  - `⌥⇧O` (default, customizable in **Shortcuts**) opens a transparent 120Hz multi-display crosshair overlay with live dimensions pill; press `Esc` or right-click to cancel. Captures the selected region directly into memory at native Retina resolution.
  - Smart mode checks QR/barcodes first, then runs OCR text recognition with Thai/CJK-aware line joining when **Keep Line Breaks** is turned off. Unsupported language tags are automatically filtered in `Fast` mode.
  - Copies recognized text or barcode payloads straight to the clipboard with optional `DockToastController` HUD and sound feedback.
  - **Auto-Open QR Web Links** (off by default) strictly allows `http://` and `https://` URLs with a non-empty host.
  - Supports **Scan Clipboard Image** and **Scan Image File** via Settings, optional hotkeys, Automation, and URL actions.
- **Contributions**:
  - Triggers: `kuranne/screen-ocr.text.captured`, `kuranne/screen-ocr.qr.detected`.
  - Conditions: `kuranne/screen-ocr.last.contains`, `kuranne/screen-ocr.last.is_url` (`bool`).
  - Automation actions: `capture_screen`, `scan_clipboard`, `scan_image_file` (`smart` | `text_only` | `qr_only`).
  - URL actions: `maitils://kuranne/screen-ocr/capture`, `capture-qr`, `clipboard`, `scan-file/<path>` (gated by opt-in `allow_url_triggers = false`).
- **Permissions**: Screen Recording (required for interactive `ScreenCaptureKit` region capture — restart Maitils once after toggling; **Scan Clipboard** and **Scan Image File** require no extra permissions).

## Menu Action (`kuranne/menu-action`, `v0.1.0`)

Non-activating floating menu bar command search popup (`⌥M` by default) powered by macOS Accessibility (`AXUIElement`), plus `PluginBus` actions and parameterized conditions for `Automation`.

- **Categories**: `Productivity`, `Navigation`, `Automation`
- **Popup features**: Scans the active or last external app's `AXMenuBar` with bounded depth/node/timeout limits, displays title + `▸` breadcrumb + native shortcut badge (`⌘E`) + checkmark state (`✓`), fuzzy search ranking, hides disabled items by default (toggleable), pins per-app **Recent** commands at the top, `↩` runs `AXPress`, **`⌘C`** copies the canonical `menu_path` (`File > Export > PDF…`), and `Esc` closes.
- **Contributions**:
  - Automation actions: `kuranne/menu-action.click_menu_item` (`target_app` optional = frontmost app, `menu_path` required) and `kuranne/menu-action.open_search`.
  - Parameterized conditions: `kuranne/menu-action.menu.checked` (`✓`) and `kuranne/menu-action.menu.enabled` (accepting `"Menu > Path"` or `"com.app.id | Menu > Path"`).
  - URL actions: `maitils://kuranne/menu-action/search` and `click/<menu-path>` (gated by opt-in `allow_url_triggers = false`).
- **Permissions**: Accessibility.

## Menu Bar (`kuranne/menu-bar`, `v0.1.0`)

Native macOS 27 menu bar manager (`modules/kuranne/menu-bar.toml`). Renders a single toggle arrow (`NSStatusItem`) only while enabled and releases both the assertion and status item immediately when disabled, uninstalled, or quit.

- **Categories**: `System`, `Productivity`, `Utilities`
- **Core mechanics**: Uses macOS 27's `MenuBarClientCore` (`MBAssessmentModeAssertion`) allowlist engine via a thin ObjC shim (`MaitilsMenuBarShim`) to cleanly hide selected apps in **Hidden Apps** (via **Add Running App…**, **Pick App…**, or bundle ID) with zero gaps and zero menu collisions. Always preserves `Maitils` and system items (`0...255`). Fails gracefully without crashing if the private API changes.
- **Triggers & Auto Re-Hide**:
  - **Hover reveal**: Shows hidden icons after a configurable delay (`hover_delay_secs`, default `0.2s`) when moving onto the right-hand menu bar strip.
  - **Scroll gesture**: Swipe **down** to show, swipe **up** to hide (normalizes macOS Natural Scrolling, ignores momentum, optional `invert_scroll_direction`).
  - **Smart auto re-hide**: Automatically re-hides after leaving the menu bar (`auto_rehide_delay_secs`, default `3.0s`) or clicking outside (`rehide_on_click_outside`), while pausing when interacting with a revealed dropdown.
  - **Global hotkey**: Customizable in **Shortcuts** (unassigned by default).
- **Contributions**:
  - Condition: `kuranne/menu-bar.state.hidden` (`bool`).
  - Automation actions: `kuranne/menu-bar.show`, `kuranne/menu-bar.hide`, `kuranne/menu-bar.toggle`.
  - Workspace Flow override: `kuranne/menu-bar.visibility` (`temporary`, `keep` | `hide` | `show`).
  - URL actions: `maitils://kuranne/menu-bar/show|hide|toggle` (gated by opt-in `allow_url_triggers = false`).
- **Permissions**: None required.

## Drop Shelf (`kuranne/drop-shelf`, `v0.1.0`)

Dropover-style temporary floating Liquid Glass shelf (`324×356pt`, non-activating) for staging files, images, text snippets, and links (`modules/kuranne/drop-shelf.toml`). Bidirectional zero-hardcoding integration with `kuranne/clipboard` over the Neutral `PluginBus` (`shelf.drop` ↔ `clipboard.history`).

- **Categories**: `Productivity`, `Utilities`, `Input`
- **Triggers & UX**:
  - Shake the cursor horizontally while dragging any file/content (`DragShakeDetector` validates `NSPasteboard.Name.drag` to prevent false triggers when moving windows), or press `⌥S` (customizable in **Shortcuts**).
  - Single compact floating Liquid Glass panel with **Pin** / **Close**, **Drag All (N)** handle, `Space` Quick Look preview (`QLPreviewPanel`), right-click Copy / Reveal / Remove, real downsampled image thumbnails, and auto-remove after successful `NSDraggingSession` drop-out + auto-hide when empty.
  - Header **Clipboard** switch button jumps directly to the Clipboard popup (`⌥V`); Clipboard itself has a **Shelf** switch button, **Send to Shelf** context action, and native real-file drag-out for every row.
- **Real-file Drag Export**: Original file references pass through without copying; text snippets export as `.<default_text_extension>` (default `txt`), images export as `.png`, and `http`/`https` links export as macOS `.webloc` files. Temporary exports are cleaned up on clear and quit. Dragging any row from the Clipboard popup (`⌥V`) without holding `⌘` uses the same exporter (`⌘+Drag` continues to reorder rows).
- **Contributions**:
  - Services: provides `shelf.drop`, consumes `clipboard.history`.
  - Triggers: `kuranne/drop-shelf.item.added`, `kuranne/drop-shelf.cleared`.
  - Conditions: `kuranne/drop-shelf.has_items` (`bool`), `kuranne/drop-shelf.item.count` (`1`, `>=2`, `<=5`).
  - Automation actions: `toggle_shelf`, `show_shelf`, `add_file`, `add_text`, `clear_shelf`.
  - URL actions: `maitils://kuranne/drop-shelf/toggle|show|add-file/<path>|add-text/<text>|clear` (gated by opt-in `allow_url_triggers = false`).
  - Apple Shortcuts & Spotlight `AppIntents`: `Open Drop Shelf`, `Add File to Drop Shelf`, `Add Text to Drop Shelf`, `Clear Drop Shelf`.
- **Permissions**: None required.

## Clipboard (`kuranne/clipboard`, `v0.5.0`)

Non-activating floating history popup plus **always-on FIFO/LIFO sequential paste**.

- **Categories**: `Input`, `Productivity`
- **Default hotkeys** (independent of Super Key, configurable in GUI):
  - `⌥V` — Searchable history popup
  - `⌥⇧V` — Sequential paste (FIFO/LIFO)
  - `⌥⇧R` — Clear sequential queue
- **Storage & privacy**: Text inline (default 256 KB cap), file URLs stored by reference (zero copying), images saved under `$XDG_DATA_HOME/maitils/clipboard/blobs/` (default 5 MB cap, cleaned on delete/eviction), ignores concealed/transient pasteboard types and `ignored_apps`.
- **Focus & Screen-Share pause**: Declares temporary override `kuranne/clipboard.capture` (`keep` | `pause`). Workspaces selecting `pause` temporarily halt recording in memory without modifying `clipboard.toml`.
- **Text transform integration**: Consumes the `text.transform` service via `PluginBus` so any provider (e.g. `kuranne/layout-fixer`) can convert the selected text entry in place while the Clipboard popup is open.
- **Direct real-file drag-out & Shelf bridge**: Drag any row out (without holding `⌘`) to export text as `.txt` (or Drop Shelf's configured `default_text_extension`), images as `.png`/`.jpg`, or files directly to Finder, Slack, Mail, or Drop Shelf. Consumes `shelf.drop` to show a **Shelf** switch button and **Send to Shelf** context action.
- **Permissions**: Accessibility (for synthetic `⌘V` auto-paste).

## Super Key (`kuranne/superkey`, `v0.4.0`)

Zero-allocation Rust state machine behind a `CGEventTap` turning one physical key into a modifier chord on hold or a tap key on quick release.

- **Categories**: `Input`, `Productivity`
- **Defaults**: **Right Option (`⌥`)** trigger, **`⌃⌥⌘` Super** chord (`include_shift = false`), **Escape** on quick tap (`250ms`). Optional **Caps Lock** trigger remaps Caps Lock → F18 via `hidutil` while active and restores on disable/exit.
- **Permissions**: Accessibility.

## Layout Typo Fixer (`kuranne/layout-fixer`, `v0.4.0`)

Fixes text typed in the wrong keyboard layout (e.g. `l;ylfu ↔ สวัสดี`) supporting EN QWERTY ↔ TH Kedmanee/Pattachote, with mixed EN+TH per-segment conversion in `Auto` mode and optional input-source switching. Provides the `text.transform` service on `PluginBus` so consumers like `kuranne/clipboard` can invoke it in place using the same shortcut.

- **Categories**: `Input`, `Productivity`
- **Permissions**: Accessibility (copy/replace selected text via `⌘C` / `⌘V`).

## Keep Awake (`kuranne/keep-awake`, `v0.5.0`)

Prevents macOS from sleeping indefinitely or for a configured duration using native `IOPMAssertion` power assertions, plus optional **Closed-Lid Mode** (`pmset -a disablesleep 1/0`) so a MacBook keeps running with the lid closed.

- **Categories**: `System`, `Power`
- **Closed-Lid Safety**: Event-driven `IOKit.ps` monitoring with configurable low-battery auto-stop (default `20%`, turns Keep Awake off completely), optional **AC Power Only** pause/resume, and crash recovery marker restoration on startup.
- **Authorization**: Uses macOS Admin Prompt immediately, with an optional one-click `visudo`-validated `/etc/sudoers.d/maitils-pmset` rule scoped solely to `/usr/bin/pmset -a disablesleep 0/1` (removable in one click) so timers, low-battery cutoff, and quit restore sleep silently.
- **URL Scheme & Contributions**: Opt-in **Allow URL Scheme Triggers** enables `maitils://kuranne/keep-awake/on|off|toggle|closed-lid` (`maitils-dev://` on Dev). Exports `kuranne/keep-awake.mode` (`snapshot_stack` workspace override) and provides the multi-owner `power.keep_awake` lease service (`acquire`, `release`, `current`) on `PluginBus`.

## Agent Noti (`kuranne/agent-noti`, `v0.7.0`)

Combines a floating token usage HUD (Liquid Glass oval Pill default or circular Ring) with clickable Liquid Glass + optional sound pings when local AI agents finish, wait for input/approval, or hit an error.

- **Categories**: `AI`, `Developer`
- **Data sources**: Incrementally watches local Antigravity, Claude Code, and Codex JSONL logs plus `~/.cache/maitils/agent-noti.json` (no API keys or network calls).
- **Left-mode alerts**: In `% Left` and `Tokens Left` modes, the HUD always pops up below `10%` remaining and when crossing enabled milestone checkpoints (`75%`, `50%`, `25%`). `Active Burn` mode remains always-on per update.
- **Contributions**: Declares triggers (`kuranne/agent-noti.{active,completed,needs_input,error}`), condition (`kuranne/agent-noti.state.active`), temporary override (`kuranne/agent-noti.focus`: `keep` | `mute_sound` | `mute`), and consumes the `power.keep_awake` service on `PluginBus` to hold sleep prevention while an agent is active.
- **Independent controls**: Toggle Token HUD, Ping HUD (Notch or Dock), Sound, Keep Awake integration, and background-only suppression separately.
