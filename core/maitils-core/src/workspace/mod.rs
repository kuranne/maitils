//! Pure-Rust schema, ID sanitization, and TOML serialization for `kuranne/workspace-flow`.
//!
//! OS-level environment settings live in [`WorkspaceEnvironment`]; plugin-specific settings
//! live generically inside [`WorkspaceProfile::plugin_overrides`] keyed by `<author>/<plugin>.<key>`.

use std::collections::BTreeMap;

use maitils_plugin_sdk::validate_any_contribution_id;
use serde::{Deserialize, Serialize};

/// Sanitizes a user-supplied profile or workspace name into a safe lowercase slug (`[a-z0-9-]`).
/// Rejects path traversal and strips leading/trailing hyphens.
pub fn sanitize_profile_id(raw: &str) -> Option<String> {
    let mut slug = String::with_capacity(raw.len());
    let mut prev_hyphen = false;
    for ch in raw.trim().to_ascii_lowercase().chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch);
            prev_hyphen = false;
        } else if (ch == '-' || ch == '_' || ch.is_ascii_whitespace())
            && !prev_hyphen
            && !slug.is_empty()
        {
            slug.push('-');
            prev_hyphen = true;
        }
    }
    let trimmed = slug.trim_matches('-').to_string();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed)
    }
}

/// Optional per-workspace OS environment toggles (all default to `"keep"`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct WorkspaceEnvironment {
    /// `"keep"` | `"light"` | `"dark"`
    pub dark_mode: String,
    /// `"keep"` | `"show"` | `"hide"`
    pub hide_desktop_icons: String,
    /// `"keep"` | `"on"` | `"off"`
    pub dock_autohide: String,
    /// `"keep"` | `"never"` | `"always"` | `"fullscreen_only"` | `"desktop_only"`
    pub menubar_autohide: String,
}

impl Default for WorkspaceEnvironment {
    fn default() -> Self {
        Self {
            dark_mode: "keep".into(),
            hide_desktop_icons: "keep".into(),
            dock_autohide: "keep".into(),
            menubar_autohide: "keep".into(),
        }
    }
}

impl WorkspaceEnvironment {
    /// Normalizes invalid values back to `"keep"`.
    pub fn sanitized(mut self) -> Self {
        self.dark_mode = match self.dark_mode.trim().to_ascii_lowercase().as_str() {
            "light" => "light".into(),
            "dark" => "dark".into(),
            _ => "keep".into(),
        };
        self.hide_desktop_icons = match self.hide_desktop_icons.trim().to_ascii_lowercase().as_str()
        {
            "show" => "show".into(),
            "hide" => "hide".into(),
            _ => "keep".into(),
        };
        self.dock_autohide = match self.dock_autohide.trim().to_ascii_lowercase().as_str() {
            "on" => "on".into(),
            "off" => "off".into(),
            _ => "keep".into(),
        };
        self.menubar_autohide = match self.menubar_autohide.trim().to_ascii_lowercase().as_str() {
            "never" | "no_hide" | "no hide" | "off" | "show" => "never".into(),
            "always" | "always_hide" | "always hide" | "on" | "hide" => "always".into(),
            "fullscreen_only" | "hide_when_full" | "hide when full" | "fullscreen" | "full_screen" => {
                "fullscreen_only".into()
            }
            "desktop_only" | "hide_in_desktop" | "hide in desktop" | "desktop" => {
                "desktop_only".into()
            }
            _ => "keep".into(),
        };
        self
    }
}

/// Bunch + DockFlow workspace definition stored in `~/.config/maitils/workspaces/<id>.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct WorkspaceProfile {
    pub id: String,
    pub name: String,
    /// Linked Dock Profile ID (empty string means keep current Dock).
    pub dock_profile: String,
    /// When `true`, re-triggering the active workspace closes apps launched by it and restores the previous Dock.
    pub toggle_mode: bool,
    pub open_apps: Vec<String>,
    pub quit_apps: Vec<String>,
    pub open_urls: Vec<String>,
    pub open_paths: Vec<String>,
    pub environment: WorkspaceEnvironment,
    /// Generic plugin overrides declared via `PluginManifest::workspace_overrides`,
    /// keyed by `<author>/<plugin>.<dotted.key>`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub plugin_overrides: BTreeMap<String, String>,
    pub on_enter_urls: Vec<String>,
    pub on_exit_urls: Vec<String>,
    pub on_enter_shell: Vec<String>,
    pub on_exit_shell: Vec<String>,
}

impl Default for WorkspaceProfile {
    fn default() -> Self {
        Self {
            id: String::new(),
            name: String::new(),
            dock_profile: String::new(),
            toggle_mode: true,
            open_apps: Vec::new(),
            quit_apps: Vec::new(),
            open_urls: Vec::new(),
            open_paths: Vec::new(),
            environment: WorkspaceEnvironment::default(),
            plugin_overrides: BTreeMap::new(),
            on_enter_urls: Vec::new(),
            on_exit_urls: Vec::new(),
            on_enter_shell: Vec::new(),
            on_exit_shell: Vec::new(),
        }
    }
}

impl WorkspaceProfile {
    /// Serializes this workspace to pretty TOML with helpful starter comments.
    pub fn to_toml_string(&self) -> Result<String, toml::ser::Error> {
        let header = "# Maitils Workspace Flow profile (Bunch + DockFlow).\n# Edit open_apps, quit_apps, open_urls, plugin_overrides, or shell hooks directly.\n\n";
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{header}{body}"))
    }

    /// Parses and sanitizes a workspace profile from TOML text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        let mut parsed: Self = toml::from_str(input)?;
        parsed.id = sanitize_profile_id(&parsed.id).unwrap_or_default();
        parsed.dock_profile = sanitize_profile_id(&parsed.dock_profile).unwrap_or_default();
        parsed.environment = parsed.environment.sanitized();
        parsed.plugin_overrides = parsed
            .plugin_overrides
            .into_iter()
            .filter_map(|(k, v)| {
                let key = k.trim().to_string();
                let val = v.trim().to_string();
                if val.is_empty() || val == "keep" || validate_any_contribution_id(&key).is_err() {
                    None
                } else {
                    Some((key, val))
                }
            })
            .collect();
        Ok(parsed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitizes_profile_ids_safely() {
        assert_eq!(sanitize_profile_id("Coding Mode!"), Some("coding-mode".into()));
        assert_eq!(sanitize_profile_id("../../etc/passwd"), Some("etcpasswd".into()));
        assert_eq!(sanitize_profile_id("  ___ "), None);
        assert_eq!(sanitize_profile_id("dev_dock 2"), Some("dev-dock-2".into()));
    }

    #[test]
    fn from_toml_str_sanitizes_id_and_dock_profile() {
        let raw = r#"
id = "../../general"
name = "Evil"
dock_profile = "../secret"
"#;
        let parsed = WorkspaceProfile::from_toml_str(raw).unwrap();
        assert!(!parsed.id.contains('/') && !parsed.id.contains(".."));
        assert!(!parsed.dock_profile.contains('/') && !parsed.dock_profile.contains(".."));
        assert_eq!(parsed.id, "general");
        assert_eq!(parsed.dock_profile, "secret");
    }

    #[test]
    fn round_trips_workspace_toml_and_plugin_overrides() {
        let mut overrides = BTreeMap::new();
        overrides.insert("kuranne/keep-awake.mode".into(), "on_closed_lid".into());
        overrides.insert("kuranne/agent-noti.focus".into(), "mute".into());
        overrides.insert("alice/pomodoro.mode".into(), "keep".into());
        overrides.insert("bad-key".into(), "on".into());

        let ws = WorkspaceProfile {
            id: "coding".into(),
            name: "Coding".into(),
            dock_profile: "dev".into(),
            toggle_mode: true,
            open_apps: vec!["com.microsoft.VSCode".into()],
            quit_apps: vec!["com.spotify.client".into()],
            open_urls: vec!["https://github.com".into()],
            open_paths: vec!["~/Projects".into()],
            environment: WorkspaceEnvironment {
                dark_mode: "dark".into(),
                hide_desktop_icons: "invalid".into(),
                dock_autohide: "on".into(),
                menubar_autohide: "hide when full".into(),
            },
            plugin_overrides: overrides,
            on_enter_urls: vec!["maitils://kuranne/audio-router/mute".into()],
            on_exit_urls: vec![],
            on_enter_shell: vec!["echo enter".into()],
            on_exit_shell: vec!["echo exit".into()],
        };
        let toml_text = ws.to_toml_string().unwrap();
        let parsed = WorkspaceProfile::from_toml_str(&toml_text).unwrap();
        assert_eq!(parsed.id, "coding");
        assert_eq!(parsed.dock_profile, "dev");
        assert_eq!(parsed.environment.dark_mode, "dark");
        assert_eq!(parsed.environment.hide_desktop_icons, "keep");
        assert_eq!(parsed.environment.dock_autohide, "on");
        assert_eq!(parsed.environment.menubar_autohide, "fullscreen_only");
        assert_eq!(
            parsed.plugin_overrides.get("kuranne/keep-awake.mode"),
            Some(&"on_closed_lid".into())
        );
        assert_eq!(
            parsed.plugin_overrides.get("kuranne/agent-noti.focus"),
            Some(&"mute".into())
        );
        assert!(!parsed.plugin_overrides.contains_key("alice/pomodoro.mode"));
        assert!(!parsed.plugin_overrides.contains_key("bad-key"));
    }
}
