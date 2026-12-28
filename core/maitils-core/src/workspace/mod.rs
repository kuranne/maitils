//! Pure-Rust schema, ID sanitization, and TOML serialization for `Workspace Flow` profiles.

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
        } else if (ch == '-' || ch == '_' || ch.is_ascii_whitespace()) && !prev_hyphen && !slug.is_empty() {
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

/// Optional per-workspace system environment toggles (all default to `"keep"`).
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
    /// `"keep"` | `"off"` | `"on"` | `"on_closed_lid"`
    pub keep_awake: String,
    /// `"keep"` | `"mute"` | `"mute_sound"`
    pub agent_noti: String,
    /// `"keep"` | `"pause"`
    pub clipboard_capture: String,
}

impl Default for WorkspaceEnvironment {
    fn default() -> Self {
        Self {
            dark_mode: "keep".into(),
            hide_desktop_icons: "keep".into(),
            dock_autohide: "keep".into(),
            menubar_autohide: "keep".into(),
            keep_awake: "keep".into(),
            agent_noti: "keep".into(),
            clipboard_capture: "keep".into(),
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
        self.hide_desktop_icons = match self.hide_desktop_icons.trim().to_ascii_lowercase().as_str() {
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
        self.keep_awake = match self.keep_awake.trim().to_ascii_lowercase().as_str() {
            "off" => "off".into(),
            "on" => "on".into(),
            "on_closed_lid" | "closed_lid" | "closed-lid" | "lid" => "on_closed_lid".into(),
            _ => "keep".into(),
        };
        self.agent_noti = match self.agent_noti.trim().to_ascii_lowercase().as_str() {
            "mute" | "silent" | "hide" | "mute_all" | "off" => "mute".into(),
            "mute_sound" | "sound_off" | "quiet" | "no_sound" => "mute_sound".into(),
            _ => "keep".into(),
        };
        self.clipboard_capture = match self.clipboard_capture.trim().to_ascii_lowercase().as_str() {
            "pause" | "paused" | "off" | "stop" => "pause".into(),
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
        let header = "# Maitils Workspace Flow profile (Bunch + DockFlow).\n# Edit open_apps, quit_apps, open_urls, or shell hooks directly.\n\n";
        let body = toml::to_string_pretty(self)?;
        Ok(format!("{header}{body}"))
    }

    /// Parses and sanitizes a workspace profile from TOML text.
    pub fn from_toml_str(input: &str) -> Result<Self, toml::de::Error> {
        let mut parsed: Self = toml::from_str(input)?;
        parsed.environment = parsed.environment.sanitized();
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
    fn round_trips_workspace_toml_and_sanitizes_env() {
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
                keep_awake: "closed-lid".into(),
                agent_noti: "mute_sound".into(),
                clipboard_capture: "pause".into(),
            },
            on_enter_urls: vec![],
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
        assert_eq!(parsed.environment.keep_awake, "on_closed_lid");
        assert_eq!(parsed.environment.agent_noti, "mute_sound");
        assert_eq!(parsed.environment.clipboard_capture, "pause");

        let legacy_toml = r#"
id = "old"
name = "Old"
[environment]
dark_mode = "light"
"#;
        let legacy = WorkspaceProfile::from_toml_str(legacy_toml).unwrap();
        assert_eq!(legacy.environment.menubar_autohide, "keep");
        assert_eq!(legacy.environment.keep_awake, "keep");
        assert_eq!(legacy.environment.agent_noti, "keep");
        assert_eq!(legacy.environment.clipboard_capture, "keep");

        assert_eq!(
            WorkspaceEnvironment { agent_noti: "silent".into(), ..Default::default() }.sanitized().agent_noti,
            "mute"
        );
        assert_eq!(
            WorkspaceEnvironment { agent_noti: "quiet".into(), ..Default::default() }.sanitized().agent_noti,
            "mute_sound"
        );
        assert_eq!(
            WorkspaceEnvironment { agent_noti: "bogus".into(), ..Default::default() }.sanitized().agent_noti,
            "keep"
        );
        assert_eq!(
            WorkspaceEnvironment { clipboard_capture: "paused".into(), ..Default::default() }.sanitized().clipboard_capture,
            "pause"
        );
        assert_eq!(
            WorkspaceEnvironment { clipboard_capture: "bogus".into(), ..Default::default() }.sanitized().clipboard_capture,
            "keep"
        );

        assert_eq!(
            WorkspaceEnvironment { keep_awake: "lid".into(), ..Default::default() }.sanitized().keep_awake,
            "on_closed_lid"
        );
        assert_eq!(
            WorkspaceEnvironment { keep_awake: "bogus".into(), ..Default::default() }.sanitized().keep_awake,
            "keep"
        );

        assert_eq!(
            WorkspaceEnvironment { menubar_autohide: "no hide".into(), ..Default::default() }.sanitized().menubar_autohide,
            "never"
        );
        assert_eq!(
            WorkspaceEnvironment { menubar_autohide: "always hide".into(), ..Default::default() }.sanitized().menubar_autohide,
            "always"
        );
        assert_eq!(
            WorkspaceEnvironment { menubar_autohide: "hide in desktop".into(), ..Default::default() }.sanitized().menubar_autohide,
            "desktop_only"
        );
        assert_eq!(
            WorkspaceEnvironment { menubar_autohide: "bogus".into(), ..Default::default() }.sanitized().menubar_autohide,
            "keep"
        );
    }
}
