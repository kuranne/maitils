# App Icon & Assets

Maitils uses a custom **Obsidian + Glacial Cyan-Indigo** Liquid Glass icon designed for both Light and Dark appearances on macOS.

## Asset Locations

- **Standalone SVGs**:
  - [assets/icon/maitils-icon-light.svg](../assets/icon/maitils-icon-light.svg)
  - [assets/icon/maitils-icon-dark.svg](../assets/icon/maitils-icon-dark.svg)
- **Flat 1024×1024 Liquid Glass layers**: `assets/icon/layers/`
  - `chevron-light.svg` / `chevron-dark.svg`
  - `pillars-light.svg` / `pillars-dark.svg`
- **Apple Icon Composer bundle**: [platforms/macos/Resources/AppIcon.icon](../platforms/macos/Resources/AppIcon.icon)

## Build Compilation

During `./platforms/macos/scripts/build-app.sh`, `xcrun actool` compiles `AppIcon.icon` into:

- `Contents/Resources/Assets.car` (primary macOS 27 Liquid Glass icon asset catalog)
- `Contents/Resources/AppIcon.icns` (fallback icon bundle)

## Editing Notes

- `AppIcon.icon/icon.json` orders `groups` **front-to-back** (index `0` is the topmost layer).
- The companion Quick Look host (`Maitils Extension.app` / `Maitils Dev Extension.app`) reuses the same Liquid Glass app icon identity.
