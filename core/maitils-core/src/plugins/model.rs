//! Data transfer types and manifest helpers for loadable Maitils pure-Rust plugins.

pub use maitils_plugin_sdk::{PluginManifest, PluginPermission, PLUGIN_API_VERSION};
use serde::{Deserialize, Serialize};

/// Parses a [`PluginManifest`] from TOML text.
pub fn parse_manifest_toml(input: &str) -> Result<PluginManifest, toml::de::Error> {
    toml::from_str(input)
}

/// Summary of an installed `.maitilsplugin` bundle discovered on disk.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstalledPluginInfo {
    /// Stable lowercase plugin identifier.
    pub id: String,
    /// Semantic version string from the installed manifest.
    pub version: String,
    /// Host ABI version from the installed manifest.
    pub plugin_api_version: u32,
    /// Absolute filesystem path to `<id>.maitilsplugin`.
    pub bundle_path: String,
    /// Full parsed manifest metadata.
    pub manifest: PluginManifest,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_defaults_permissions_to_empty() {
        let toml_str = r#"
id = "demo"
name = "Demo"
category = "Utilities"
version = "0.1.0"
plugin_api_version = 2
summary = "Demo plugin"
system_image = "star"
tint = "blue"
library = "libdemo.dylib"
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        assert!(manifest.permissions.is_empty());
        assert_eq!(manifest.library, "libdemo.dylib");
    }

    #[test]
    fn manifest_parses_declared_permissions() {
        let toml_str = r#"
id = "superkey"
name = "Super Key"
category = "Input & Productivity"
version = "0.1.0"
plugin_api_version = 2
summary = "Super modifier chord"
system_image = "command"
tint = "indigo"
library = "libmaitils_plugin_superkey.dylib"

[[permissions]]
id = "accessibility"
title = "Accessibility (Input Monitoring)"
reason = "Intercepts the configured trigger key via CGEventTap."
"#;
        let manifest = parse_manifest_toml(toml_str).unwrap();
        assert_eq!(manifest.permissions.len(), 1);
        assert_eq!(manifest.permissions[0].id, "accessibility");
    }
}
