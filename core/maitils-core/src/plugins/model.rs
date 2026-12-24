//! Data transfer types and manifest schema for loadable Maitils plugins.

use serde::{Deserialize, Serialize};

/// Host plugin ABI version matched against each plugin bundle's `manifest.toml`.
pub const PLUGIN_API_VERSION: u32 = 1;

/// Permission declared by a plugin and presented to the user before installation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginPermission {
    /// Stable permission identifier (e.g. `"accessibility"`, `"media_remote"`, `"automation"`, `"clipboard"`).
    pub id: String,
    /// Human-readable title displayed in the consent sheet.
    pub title: String,
    /// Concise explanation of why the plugin requires this permission.
    pub reason: String,
}

/// Metadata declared inside `<id>.maitilsplugin/Contents/Resources/manifest.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginManifest {
    /// Stable lowercase plugin identifier (`[a-z0-9-]+`).
    pub id: String,
    /// Human-readable display name.
    pub name: String,
    /// Settings section grouping label (for example, `"Media & Automation"`).
    pub category: String,
    /// Semantic version string of this plugin bundle.
    pub version: String,
    /// Host ABI version required by this bundle.
    pub plugin_api_version: u32,
    /// Concise single-sentence description shown in hover help.
    pub summary: String,
    /// SF Symbol name displayed in the icon badge.
    pub system_image: String,
    /// Named tint token (`"orange"`, `"indigo"`, `"cyan"`, `"blue"`, etc.).
    pub tint: String,
    /// Objective-C runtime principal class name inside the bundle.
    pub principal_class: String,
    /// Permissions declared by the plugin and reviewed before installation.
    #[serde(default)]
    pub permissions: Vec<PluginPermission>,
}

impl PluginManifest {
    /// Parses a `PluginManifest` from TOML text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        toml::from_str(input)
    }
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
plugin_api_version = 1
summary = "Demo plugin"
system_image = "star"
tint = "blue"
principal_class = "DemoPluginEntry"
"#;
        let manifest = PluginManifest::from_toml_str(toml_str).unwrap();
        assert!(manifest.permissions.is_empty());
    }

    #[test]
    fn manifest_parses_declared_permissions() {
        let toml_str = r#"
id = "superkey"
name = "Super Key"
category = "Input & Productivity"
version = "0.1.0"
plugin_api_version = 1
summary = "Super modifier chord"
system_image = "command"
tint = "indigo"
principal_class = "SuperKeyPluginEntry"

[[permissions]]
id = "accessibility"
title = "Accessibility (Input Monitoring)"
reason = "Intercepts the configured trigger key via CGEventTap."
"#;
        let manifest = PluginManifest::from_toml_str(toml_str).unwrap();
        assert_eq!(manifest.permissions.len(), 1);
        assert_eq!(manifest.permissions[0].id, "accessibility");
        assert_eq!(
            manifest.permissions[0].title,
            "Accessibility (Input Monitoring)"
        );
    }
}
