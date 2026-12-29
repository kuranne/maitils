# Maitils Agent Guidelines

Repository-specific engineering and UI rules for AI agents and contributors. All code, comments, docstrings (`///`), commits, and documentation in this repo must be **English only**.

## Core Principles

- **No hardcoding**: Never hardcode user-specific IDs, personal URLs, target app bundle IDs, absolute paths, or magic values in logic or defaults. Make targets, watch lists, whitelists, hotkeys, and paths configurable via per-module XDG TOML (`~/.config/maitils/modules/<module>.toml`).
- **Minimal & lightweight**: Optimize for low memory usage, fast startup, and zero idle overhead. Disabled modules must immediately stop all listeners, timers, event taps, and subprocesses.
- **DRY (no duplicated code)**: Reuse shared UI primitives (`AppleSettingsComponents.swift`), shared Rust core helpers (`maitils-core`), and shared C-ABI constants (`MaitilsSyntheticEvent`) instead of copying logic across modules.
- **Event-driven over polling**: Prefer OS notifications, `DispatchSource`, `CGEventTap`, and streaming adapters. Use lightweight change-count checks only when the OS provides no push notification (e.g. `NSPasteboard`).

## External Dependencies

- You may add well-known, actively maintained external libraries (Rust crates or Swift packages) **without asking first** when they power a major feature or meaningfully reduce bug/security risk compared to hand-rolling.
- Do not pull bloated dependency trees for trivial helpers; keep release binary size and memory footprint lean.

## Architecture Boundaries

- **Rust core first** (`core/maitils-core`, `core/maitils-ffi`): Place all config schemas, validation, atomic persistence, migrations, state machines, and pure logic in Rust.
- **Thin native OS shells** (`platforms/macos`; future Windows C# .NET / Linux Rust): Keep shells limited to OS APIs (SwiftUI/AppKit, `NSWorkspace`, `CGEventTap`, `NSPasteboard`, global hotkeys) and link `target/release/libmaitils_ffi.a` statically on macOS.
- **Live config reload**: Per-module TOML changes (from UI or disk) must take effect immediately using atomic writes and safe backward-compatible migrations. Never delete legacy config files during automatic migration.

## Native OS UI Guidelines

Follow each platform's native HIG (Apple System Settings on macOS; Fluent/WinUI on Windows; GTK/libadwaita on Linux).

### macOS (`platforms/macos`)

- **Single-window host app**: Never add `MenuBarExtra` or `LSUIElement`. Keep `.windowToolbarStyle(.unified)` on the main window. Closing the main window switches to `NSApp.setActivationPolicy(.accessory)` (hidden from Dock while running in the background) and reopening restores `.regular`.
- **Top-level navigation**: Unified macOS 27 Liquid Glass segmented toolbar (`Features` | `Shortcuts` | `General`). Keep toolbar roots lightweight (observe only router state and hide shared background pill on `.navigation` title).
- **Features list & sheets**: Group features with `SettingsFeatureRow` (squircle icon + title + inline toggle + `ⓘ`). Clicking `ⓘ` opens a native modal `.sheet` (`SettingsSheetContainer`) with `?`, `Reset Defaults`, and prominent `Done`.
- **Plain Apple status text**: Use `SettingsStatusText` (`.secondary` normal, `.orange` warnings/missing permissions). Do **not** use colored dot-pills or capsule badges in Settings rows.
- **Blank-friendly numeric defaults**: Use `SettingsIntField` / `SettingsDoubleField` so clearing a field leaves it blank with the default shown only as faint placeholder text while applying the default underneath. Never snap defaults back into the field.
- **Help text & popovers**: Use `SettingsInlineDescription` to render muted descriptions inline beneath rows or in section footers; long descriptions automatically truncate with an accent `Learn More…` button backed by AppKit `NSPopover` (**never** SwiftUI `.popover` inside `Form(.grouped)`). Reserve click-only `SettingsHelpButton` (`?`) for sheet/page footers.
- **Canvas & lists**: Hide default `Form(.grouped)` scroll background and use `SettingsCanvasBackground` (`underPageBackgroundColor` dark / `windowBackgroundColor` light). Use `SettingsEditableListBox` (`+ | −`) for editable lists.
- **Floating popups** (e.g. Clipboard): Use a true `.nonactivatingPanel` (`orderFrontRegardless()` + `makeKey()`, `hidesOnDeactivate = false`, never `NSApp.activate`). Restore focus to the previous external app before synthesizing `⌘V`, and tag synthetic events with `MaitilsSyntheticEvent.tag`.

## Verification & Git Workflow

- **Required check before commit**: Run `scripts/build_test_workflow.py` (`mode: "check"`) and ensure all 6 stages pass (`test-rust`, `lint-macos`, `build-rust`, `test-macos`, `build-macos`, `verify-app`).
- **Git flow**: Follow [CONTRIBUTING.md](CONTRIBUTING.md) (`feat/**`, `fix/**`, `docs/**` → squash PR → `dev` → `release` → `main` → `dev`) using atomic conventional commits (`type(scope): description`).
- **TCC gotcha**: Ad-hoc codesigning rebuilds of `dist/Maitils.app` change its CDHash and invalidate macOS Accessibility permission; toggle/re-add the app in **System Settings → Privacy & Security → Accessibility** when testing `CGEventTap` or auto-paste.
