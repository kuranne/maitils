//! Data transfer types and manifest helpers for loadable Maitils pure-Rust plugins.

pub use maitils_plugin_sdk::{
    AdditionalAppExtension, AppExtensionManifest, PluginManifest, PluginPermission,
    PLUGIN_API_VERSION,
};
use serde::{Deserialize, Serialize};

/// Parses a [`PluginManifest`] from TOML text and normalizes its resolved categories.
pub fn parse_manifest_toml(input: &str) -> Result<PluginManifest, toml::de::Error> {
    let mut manifest: PluginManifest = toml::from_str(input)?;
    manifest.categories = manifest.resolved_categories();
    Ok(manifest)
}

/// Summary of an installed `.maitilsplugin` bundle discovered on disk.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct InstalledPluginInfo {
    /// Stable scoped plugin identifier (`<author>/<plugin>`).
    pub id: String,
    /// Semantic version string from the installed manifest.
    pub version: String,
    /// Host ABI version from the installed manifest.
    pub plugin_api_version: u32,
    /// Absolute filesystem path to `<plugin>.maitilsplugin`.
    pub bundle_path: String,
    /// Full parsed manifest metadata.
    pub manifest: PluginManifest,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_defaults_permissions_and_contracts_to_empty() {
        let toml_str = r#"
id = "demo/single"
name = "Demo"
category = "Utilities"
version = "0.1.0"
plugin_api_version = 5
summary = "Demo plugin"
system_image = "star"
tint = "blue"
library = "libdemo.dylib"
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        assert!(manifest.permissions.is_empty());
        assert!(manifest.contracts.is_empty());
        assert_eq!(manifest.library, "libdemo.dylib");
    }

    #[test]
    fn manifest_parses_generic_contracts_and_permissions() {
        let toml_str = r#"
id = "kuranne/superkey"
name = "Super Key"
category = "Input & Productivity"
version = "0.1.0"
plugin_api_version = 5
summary = "Super modifier chord"
system_image = "command"
tint = "indigo"
library = "libmaitils_plugin_superkey.dylib"

[[permissions]]
id = "accessibility"
title = "Accessibility (Input Monitoring)"
reason = "Intercepts the configured trigger key via CGEventTap."

[[contracts]]
contract_type = "kuranne/automation.action/1"
id = "kuranne/superkey.reset"
descriptor = { label = "Reset", action = "reset" }
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        assert_eq!(manifest.permissions.len(), 1);
        assert_eq!(manifest.contracts.len(), 1);
        assert_eq!(manifest.contracts[0].id, "kuranne/superkey.reset");
        assert_eq!(manifest.contracts[0].descriptor["label"], "Reset");
    }

    #[test]
    fn manifest_parses_platforms_and_native_ui() {
        let toml_str = r#"
id = "demo/custom"
name = "Custom"
category = "Utilities"
version = "0.2.0"
plugin_api_version = 5
summary = "Hybrid native UI plugin"
system_image = "sparkles"
tint = "blue"
library = "libcustom.dylib"
platforms = ["macos", "linux"]

[native_ui]
macos = "libcustom_ui.dylib"
linux = "libcustom_ui.so"
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        assert_eq!(manifest.platforms, vec!["macos", "linux"]);
        assert!(manifest.supports_os("macos"));
        assert!(!manifest.supports_os("windows"));
        assert_eq!(
            manifest.native_ui_library_for_os("macos"),
            Some("libcustom_ui.dylib")
        );
        assert!(manifest.app_extension.is_none());
    }

    #[test]
    fn manifest_parses_extra_app_extensions() {
        let toml_str = r#"
id = "kuranne/quicklook"
name = "Quick Look"
category = "Utilities"
version = "0.3.0"
plugin_api_version = 5
summary = "Quick Look extensions"
system_image = "eye"
tint = "blue"
library = "libmaitils_plugin_quicklook.dylib"
platforms = ["macos"]

[app_extension]
companion_app = "Contents/Resources/Maitils Extension.app"
appex_path = "Contents/Resources/Maitils Extension.app/Contents/PlugIns/MaitilsQuickLook.appex"
bundle_id = "local.kuranne.maitils.quicklook.preview"
config_mirror_subdir = "MaitilsQuickLook"

[[app_extension.extra_extensions]]
appex_path = "Contents/Resources/Maitils Extension.app/Contents/PlugIns/MaitilsQuickLookThumbnail.appex"
bundle_id = "local.kuranne.maitils.quicklook.thumbnail"
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        let appex = manifest
            .app_extension
            .expect("expected app_extension metadata");
        assert_eq!(appex.extra_extensions.len(), 1);
        assert_eq!(
            appex.extra_extensions[0].bundle_id,
            "local.kuranne.maitils.quicklook.thumbnail"
        );
    }
}
