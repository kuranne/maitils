# App Icon & Assets

Maitils uses a custom **Warm Terracotta Copper + Sand/Ivory + Charcoal/Gunmetal** 4-layer Liquid Glass fan-pivot icon designed for Light, Dark, and Tinted appearances on macOS.

## Asset Locations

- **Standalone SVGs** (with full drop shadows, rim highlights, and ambient glow):
  - [assets/icon/maitils-icon-light.svg](../assets/icon/maitils-icon-light.svg)
  - [assets/icon/maitils-icon-dark.svg](../assets/icon/maitils-icon-dark.svg)
- **Flat 1024×1024 Liquid Glass layers** (`assets/icon/layers/`):
  - `pivot-ring-light.svg` / `pivot-ring-dark.svg` (frontmost hardware pivot ring)
  - `center-blade-light.svg` / `center-blade-dark.svg` (V-notched center spine)
  - `inner-blades-light.svg` / `inner-blades-dark.svg` (inner sand/ivory blades)
  - `outer-blades-light.svg` / `outer-blades-dark.svg` (back terracotta/anodized copper blades)
- **Apple Icon Composer bundle**: [platforms/macos/Resources/AppIcon.icon](../platforms/macos/Resources/AppIcon.icon)

## Build Compilation

During `./platforms/macos/scripts/build-app.sh`, `xcrun actool` compiles `AppIcon.icon` into:

- `Contents/Resources/Assets.car` (primary macOS 27 Liquid Glass icon asset catalog)
- `Contents/Resources/AppIcon.icns` (fallback icon bundle)

## Editing Notes

- `AppIcon.icon/icon.json` orders `groups` **front-to-back** (index `0` is `PivotRing`, index `3` is `OuterBlades`).
- Keep complex `<filter>` drop shadows out of `AppIcon.icon/Assets/*.svg`; macOS Icon Composer / `actool` applies native Liquid Glass lighting, specular highlights, translucency, and shadows automatically from `icon.json`.
- The companion Quick Look host (`Maitils Extension.app` / `Maitils Dev Extension.app`) reuses the same Liquid Glass app icon identity.
