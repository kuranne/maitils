//! Typed configuration structs persisted as per-module XDG TOML files.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::clipboard::HotkeyBinding;

/// Header comments prepended when writing `general.toml`.
pub const GENERAL_HEADER_COMMENTS: &str =
    "# Maitils general configuration (XDG TOML).\n# Changes saved to this file take effect immediately.\n\n";

/// Header comments prepended when writing `modules/music-action.toml`.
pub const MUACTLN_HEADER_COMMENTS: &str =
    "# Music Action module configuration.\n# Changes saved to this file take effect immediately.\n\n";

/// Default play trigger link for `Music Action`.
pub const DEFAULT_PLAY_URL: &str = "";

/// Default pause trigger link for `Music Action`.
pub const DEFAULT_PAUSE_URL: &str = "";

/// Default debounce delay in seconds before firing trigger links.
pub const DEFAULT_DELAY_SECS: f64 = 3.0;

/// Default media application whitelist for `Muactln`.
pub const DEFAULT_APP_WHITELIST: &[&str] = &["com.spotify.client"];

/// Default macOS path to MediaRemoteAdapter's perl entry point.
pub const DEFAULT_ADAPTER_SCRIPT: &str =
    "/Applications/WallpaperMachine.app/Contents/Resources/mediaremote-adapter.pl";

/// Default macOS path to MediaRemoteAdapter.framework.
pub const DEFAULT_ADAPTER_FRAMEWORK: &str =
    "/Applications/WallpaperMachine.app/Contents/Frameworks/MediaRemoteAdapter.framework";

/// Default GitHub Releases plugin catalog URL stored in `general.toml`.
pub const DEFAULT_PLUGIN_REGISTRY_URL: &str =
    "https://github.com/kuranne/maitils/releases/latest/download/catalog.json";

fn default_language() -> String {
    "system".to_string()
}

/// Global application settings stored in `general.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct GeneralConfig {
    /// UI language preference (`"system"` or a lowercase language code such as `"en"`, `"th"`).
    #[serde(default = "default_language")]
    pub language: String,
    /// Primary registry JSON URL used when installing official Maitils plugins.
    pub plugin_registry_url: String,
    /// Additional custom or community `catalog.json` URLs merged into the Store.
    #[serde(default)]
    pub plugin_registry_urls: Vec<String>,
    /// Optional global hotkeys toggling installed plugins on/off (`plugin_id -> HotkeyBinding`).
    #[serde(default)]
    pub plugin_toggle_hotkeys: BTreeMap<String, HotkeyBinding>,
}

impl Default for GeneralConfig {
    fn default() -> Self {
        Self {
            language: default_language(),
            plugin_registry_url: DEFAULT_PLUGIN_REGISTRY_URL.to_string(),
            plugin_registry_urls: Vec::new(),
            plugin_toggle_hotkeys: BTreeMap::new(),
        }
    }
}

impl GeneralConfig {
    /// Returns `"system"` when unset or a normalized lowercase primary language code.
    pub fn normalized_language(&self) -> String {
        let trimmed = self.language.trim().to_ascii_lowercase();
        if trimmed.is_empty() || trimmed == "system" {
            "system".to_string()
        } else {
            trimmed
                .split(['-', '_', '.'])
                .next()
                .filter(|s| !s.is_empty())
                .unwrap_or("system")
                .to_string()
        }
    }

    /// Returns deduplicated non-empty catalog URLs starting with `plugin_registry_url`.
    pub fn effective_registry_urls(&self) -> Vec<String> {
        let mut urls = Vec::new();
        for raw in std::iter::once(self.plugin_registry_url.as_str())
            .chain(self.plugin_registry_urls.iter().map(String::as_str))
        {
            let trimmed = raw.trim();
            if !trimmed.is_empty() && !urls.iter().any(|existing: &String| existing == trimmed) {
                urls.push(trimmed.to_string());
            }
        }
        urls
    }

    /// Serializes global settings to formatted TOML with header comments.
    pub fn to_toml_string(&self) -> Result<String, toml::ser::Error> {
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{GENERAL_HEADER_COMMENTS}{body}"))
    }

    /// Parses global settings from `general.toml` text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        toml::from_str(input)
    }
}

/// Configuration for the `Music Action` module stored in `modules/music-action.toml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct MuactlnConfig {
    /// Whether `Music Action` actively listens for media events and fires trigger links.
    pub enabled: bool,
    /// Link URL opened when playback starts.
    pub play_url: String,
    /// Link URL opened when playback pauses or stops.
    pub pause_url: String,
    /// Delay in seconds before firing `play_url`.
    pub play_delay: f64,
    /// Delay in seconds before firing `pause_url`.
    pub pause_delay: f64,
    /// Application bundle identifiers or localized names allowed to trigger links.
    pub app_whitelist: Vec<String>,
    /// Lowercased browser domain substrings allowed to trigger links.
    pub website_whitelist: Vec<String>,
    /// Optional watch list: triggers only fire if at least one listed app is currently running.
    pub required_running_apps: Vec<String>,
    /// Path to `mediaremote-adapter.pl` on macOS.
    pub adapter_script: String,
    /// Path to `MediaRemoteAdapter.framework` on macOS.
    pub adapter_framework: String,
}

impl Default for MuactlnConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            play_url: DEFAULT_PLAY_URL.to_string(),
            pause_url: DEFAULT_PAUSE_URL.to_string(),
            play_delay: DEFAULT_DELAY_SECS,
            pause_delay: DEFAULT_DELAY_SECS,
            app_whitelist: DEFAULT_APP_WHITELIST
                .iter()
                .map(|s| (*s).to_string())
                .collect(),
            website_whitelist: Vec::new(),
            required_running_apps: Vec::new(),
            adapter_script: DEFAULT_ADAPTER_SCRIPT.to_string(),
            adapter_framework: DEFAULT_ADAPTER_FRAMEWORK.to_string(),
        }
    }
}

impl MuactlnConfig {
    /// Clamps negative, NaN, or infinite delay values to `0.0`.
    pub fn sanitized(mut self) -> Self {
        self.play_delay = sanitize_delay(self.play_delay);
        self.pause_delay = sanitize_delay(self.pause_delay);
        self
    }

    /// Serializes `MuactlnConfig` as flat top-level keys in `modules/muactln.toml`.
    pub fn to_toml_string(&self) -> Result<String, toml::ser::Error> {
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{MUACTLN_HEADER_COMMENTS}{body}"))
    }

    /// Parses and sanitizes `MuactlnConfig` from `modules/muactln.toml` text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        let parsed: Self = toml::from_str(input)?;
        Ok(parsed.sanitized())
    }
}

/// Legacy single-file wrapper used exclusively for migrating `[modules.muactln]` from `config.toml`.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(crate) struct LegacyConfigFile {
    pub(crate) modules: LegacyModulesTable,
}

/// Nested `[modules]` table in the legacy single-file `config.toml`.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub(crate) struct LegacyModulesTable {
    #[serde(alias = "music-action", alias = "music_action")]
    pub(crate) muactln: Option<MuactlnConfig>,
}

/// Ensures delay seconds are finite and non-negative.
fn sanitize_delay(value: f64) -> f64 {
    if value.is_finite() && value > 0.0 {
        value
    } else {
        0.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_flat_muactln_toml_and_sanitizes_delays() {
        let original = MuactlnConfig {
            enabled: false,
            play_url: "shortcuts://run-shortcut?name=Play".to_string(),
            pause_url: "https://example.com/pause".to_string(),
            play_delay: -1.5,
            pause_delay: f64::NAN,
            app_whitelist: vec!["com.spotify.client".to_string(), "IINA".to_string()],
            website_whitelist: vec!["youtube.com".to_string()],
            required_running_apps: vec!["app.wallpapermachine".to_string()],
            adapter_script: "/custom/adapter.pl".to_string(),
            adapter_framework: "/custom/Adapter.framework".to_string(),
        };

        let encoded = original.to_toml_string().expect("serialize TOML");
        assert!(!encoded.contains("[modules.muactln]"));
        assert!(encoded.contains("play_url = \"shortcuts://run-shortcut?name=Play\""));
        assert!(encoded.contains("required_running_apps = [\"app.wallpapermachine\"]"));

        let decoded = MuactlnConfig::from_toml_str(&encoded).expect("parse TOML");
        assert_eq!(decoded.play_delay, 0.0);
        assert_eq!(decoded.pause_delay, 0.0);
        assert!(!decoded.enabled);
        assert_eq!(decoded.website_whitelist, vec!["youtube.com".to_string()]);
        assert_eq!(
            decoded.required_running_apps,
            vec!["app.wallpapermachine".to_string()]
        );
    }

    #[test]
    fn parses_general_toml() {
        let mut cfg = GeneralConfig::default();
        cfg.language = "th".to_string();
        cfg.plugin_toggle_hotkeys
            .insert("keep-awake".to_string(), HotkeyBinding::popup_default());
        let encoded = cfg.to_toml_string().expect("serialize");
        let decoded = GeneralConfig::from_toml_str(&encoded).expect("parse");
        assert_eq!(decoded, cfg);
        assert_eq!(decoded.normalized_language(), "th");

        let legacy = GeneralConfig::from_toml_str("plugin_registry_url = \"https://example.com/c.json\"").expect("legacy parse");
        assert_eq!(legacy.normalized_language(), "system");
    }
}
