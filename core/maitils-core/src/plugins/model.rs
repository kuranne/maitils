//! Data transfer types and manifest schema for loadable Maitils plugins.

use serde::{Deserialize, Serialize};

/// Host plugin ABI version matched against each plugin bundle's `manifest.toml`.
pub const PLUGIN_API_VERSION: u32 = 1;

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
