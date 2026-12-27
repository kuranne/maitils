# Development & Build

## Task Runner (`run`)

Maitils declares its build, lint, test, and verification tasks in [Run.toml](../Run.toml) using **[run](https://github.com/kuranne/run.git)**.

```bash
# List all declared tasks
run --list --json

# Common tasks
run test --json     # Rust workspace + macOS Swift tests
run build --json    # Release Rust core + macOS app bundle + plugin catalog
run check --json    # Full lint + test + build + bundle verification
```

For orchestrated multi-stage execution (parallel Rust tests + macOS lint, release Rust core build, then sequential Swift test/build/bundle verification), run [scripts/build_test_workflow.py](../scripts/build_test_workflow.py) with `/run-workflow` (`Args={"mode": "check"}`).

## Manual Commands

```bash
# Rust core, FFI, SDK, and all plugins
cargo test --workspace

# Build release static library for macOS linking
cargo build --release -p maitils-ffi

# Swift bridge tests
swift test --package-path platforms/macos

# Build production or isolated dev app bundle + plugin catalog
./platforms/macos/scripts/build-app.sh release prod   # dist/Maitils.app
./platforms/macos/scripts/build-app.sh release dev    # dist/Maitils Dev.app
```

Pass `RELEASE_BASE_URL` when cutting a release so `dist/plugins/catalog.json` contains full download URLs:

```bash
RELEASE_BASE_URL="https://github.com/kuranne/maitils/releases/download/vX.Y.Z" \
  ./platforms/macos/scripts/build-app.sh release prod
```

## Xcode Project

Open [platforms/macos/Maitils.xcodeproj](../platforms/macos/Maitils.xcodeproj) for native debugging, unit tests, and SwiftUI/AppIntents development.

- Signing settings live in `Maitils.xcconfig`, which optionally includes a gitignored `platforms/macos/Local.xcconfig` containing your personal `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY = Apple Development`. Never commit `Local.xcconfig`.
- In Debug (`PRODUCT_NAME = "Maitils Dev"`), `EXECUTABLE_NAME = Maitils` must match `CFBundleExecutable` in `Info.plist`.

## Signing, AppIntents & TCC Notes

- **Auto-detected signing**: `build-app.sh` and `build-quicklook-appex.sh` automatically pick the first valid `Developer ID Application` or `Apple Development` identity (override with `MAITILS_SIGN_IDENTITY`; falls back to ad-hoc signing for CI).
- **AppIntents (`LinkDaemon`)**: macOS `linkd` rejects `AppIntents` from ad-hoc signed apps (`LinkDaemon.ProcessRegistry.Errors error 0`). Use a real development/distribution certificate when testing Spotlight or Shortcuts actions.
- **Metadata extraction**: `xcrun appintentsmetadataprocessor` writes `Metadata.appintents/` directly into `Contents/Resources` using SwiftPM's emitted `*.swiftconstvalues`.
- **Single `AppShortcutsProvider` limit**: macOS allows only one `AppShortcutsProvider` per target and at most 10 `AppShortcut` entries total (`MusicSpotlightShortcuts` currently registers 8 Music Spotlight + 2 Workspace Flow shortcuts).
- **Accessibility TCC reset**: Ad-hoc rebuilds change the app CDHash and invalidate macOS Accessibility permission. Re-toggle or re-add `Maitils.app` under **System Settings → Privacy & Security → Accessibility** when testing `CGEventTap` or auto-paste.
