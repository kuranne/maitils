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

Pass `RELEASE_BASE_URL` when cutting a release so `dist/plugins/catalog.json` contains full download URLs, and package a drag-to-Applications DMG with `package-dmg.sh`:

```bash
RELEASE_BASE_URL="https://github.com/kuranne/maitils/releases/download/vX.Y.Z" \
  ./platforms/macos/scripts/build-app.sh release prod
./platforms/macos/scripts/package-dmg.sh dist/Maitils.app dist/Maitils-vX.Y.Z-macos-arm64.dmg "Maitils"
```

## Automated Release Pipeline (`xcode-27`)

Pushing a tag `v*` triggers `.github/workflows/release.yml` (2 jobs to minimize runner time):
1. `verify-release` (`ubuntu-latest`): validates SemVer tag format and version parity across the 4 core crates, `Info.plist`, and plugin manifests.
2. `build-macos-release` (`xcode-27`): caches Rust and SwiftPM build artifacts, builds `Maitils.app`, all 14 ABI v5 plugins, `Maitils-vX.Y.Z-macos-arm64.dmg`, `Maitils-vX.Y.Z-macos-arm64.tar.gz`, `catalog.json`, and `SHA256SUMS.txt`, runs single-pass DMG notarization when configured (stapling both `.dmg` and `.app`), and publishes directly to the GitHub Release (use `workflow_dispatch` with `dry_run: true` to upload a 3-day artifact without publishing).

Signing & notarization are **conditional**:
- Without secrets configured, CI falls back automatically to ad-hoc signing (`-`).
- Adding the following repository secrets enables **Developer ID Application** signing with Hardened Runtime (`platforms/macos/Resources/Maitils.entitlements`) plus `notarytool` notarization & stapling:
  - `MACOS_CERT_P12_BASE64` — Base64-encoded `.p12` containing a `Developer ID Application` certificate
  - `MACOS_CERT_PASSWORD` — Password for the `.p12` archive
  - `APPLE_NOTARY_KEY_BASE64` — Base64-encoded App Store Connect API key (`.p8`)
  - `APPLE_NOTARY_KEY_ID` — Key ID for the `.p8` key
  - `APPLE_NOTARY_ISSUER_ID` — Issuer ID for the App Store Connect API key
- Adding `HOMEBREW_TAP_TOKEN` (a GitHub token with `contents:write` on `kuranne/homebrew-tap`) automatically bumps `Casks/maitils.rb` (`version` and `sha256`) after each published release via `scripts/ci/update-homebrew-tap.sh`.

## Xcode Project

Open [platforms/macos/Maitils.xcodeproj](../platforms/macos/Maitils.xcodeproj) for native debugging, unit tests, and SwiftUI/AppIntents development.

- Signing settings live in `Maitils.xcconfig`, which optionally includes a gitignored `platforms/macos/Local.xcconfig` containing your personal `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY = Apple Development`. Never commit `Local.xcconfig`.
- In Debug (`PRODUCT_NAME = "Maitils Dev"`), `EXECUTABLE_NAME = Maitils` must match `CFBundleExecutable` in `Info.plist`.

## Signing, AppIntents & TCC Notes

- **Auto-detected signing**: `build-app.sh` and `build-quicklook-appex.sh` automatically pick the first valid `Developer ID Application` or `Apple Development` identity (override with `MAITILS_SIGN_IDENTITY`; falls back to ad-hoc signing for CI).
- **AppIntents (`LinkDaemon`)**: macOS `linkd` rejects `AppIntents` from ad-hoc signed apps (`LinkDaemon.ProcessRegistry.Errors error 0`). Use a real development/distribution certificate when testing Spotlight or Shortcuts actions.
- **Metadata extraction**: `xcrun appintentsmetadataprocessor` writes `Metadata.appintents/` directly into `Contents/Resources` using SwiftPM's emitted `*.swiftconstvalues`.
- **Single `AppShortcutsProvider` limit**: macOS allows only one `AppShortcutsProvider` per target and at most 10 `AppShortcut` entries total (`MaitilsShortcuts` currently registers 8 cross-plugin shortcuts, leaving 2 slots free).
- **Accessibility TCC reset**: Ad-hoc rebuilds change the app CDHash and invalidate macOS Accessibility permission. Re-toggle or re-add `Maitils.app` under **System Settings → Privacy & Security → Accessibility** when testing `CGEventTap` or auto-paste.
