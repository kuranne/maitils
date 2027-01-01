//! XDG Base Directory resolution for Maitils's per-module configuration and data files.

use std::path::{Path, PathBuf};

use crate::modules::ModuleId;

/// Subdirectory name created beneath `$XDG_CONFIG_HOME` / `$XDG_DATA_HOME`.
pub const APP_DIR_NAME: &str = "maitils";

/// Subdirectory holding individual module TOML configuration files.
pub const MODULES_DIR_NAME: &str = "modules";

/// File name for application-wide settings.
pub const GENERAL_CONFIG_FILE_NAME: &str = "general.toml";

/// Legacy single-file configuration name kept only for automatic one-time migration.
pub const LEGACY_CONFIG_FILE_NAME: &str = "config.toml";

/// Resolves the app subdirectory name from optional `MAITILS_APP_DIR`, validating `[a-z0-9-]`.
pub fn resolved_app_dir_name() -> String {
    let raw = std::env::var("MAITILS_APP_DIR").ok();
    match raw.as_deref().map(str::trim).filter(|s| {
        !s.is_empty()
            && s.bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    }) {
        Some(valid) => valid.to_string(),
        None => APP_DIR_NAME.to_string(),
    }
}

/// Resolves the Maitils configuration directory using an explicit app subdirectory name.
pub fn config_directory_with_app_dir(
    xdg_config_home: Option<&str>,
    home_dir: &Path,
    app_dir_name: &str,
) -> PathBuf {
    let base = match xdg_config_home.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => expand_tilde(raw, home_dir),
        None => home_dir.join(".config"),
    };
    base.join(app_dir_name)
}

/// Resolves the Maitils configuration directory using optional XDG override and home directory.
pub fn config_directory(xdg_config_home: Option<&str>, home_dir: &Path) -> PathBuf {
    config_directory_with_app_dir(xdg_config_home, home_dir, APP_DIR_NAME)
}

fn non_empty_env(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

/// Resolves the Windows config directory (`XDG_CONFIG_HOME` -> `APPDATA` -> `USERPROFILE/.config`).
pub fn resolve_windows_config_dir(
    xdg_config_home: Option<&str>,
    appdata: Option<&str>,
    userprofile: Option<&str>,
    app_dir_name: &str,
) -> Option<PathBuf> {
    if let Some(xdg) = xdg_config_home.map(str::trim).filter(|s| !s.is_empty()) {
        let home = userprofile
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(xdg));
        return Some(expand_tilde(xdg, &home).join(app_dir_name));
    }
    if let Some(base) = appdata.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(PathBuf::from(base).join(app_dir_name));
    }
    userprofile
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|u| PathBuf::from(u).join(".config").join(app_dir_name))
}

/// Resolves the Windows data directory (`XDG_DATA_HOME` -> `LOCALAPPDATA` -> `USERPROFILE/.local/share`).
pub fn resolve_windows_data_dir(
    xdg_data_home: Option<&str>,
    localappdata: Option<&str>,
    userprofile: Option<&str>,
    app_dir_name: &str,
) -> Option<PathBuf> {
    if let Some(xdg) = xdg_data_home.map(str::trim).filter(|s| !s.is_empty()) {
        let home = userprofile
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(xdg));
        return Some(expand_tilde(xdg, &home).join(app_dir_name));
    }
    if let Some(base) = localappdata.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(PathBuf::from(base).join(app_dir_name));
    }
    userprofile
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|u| PathBuf::from(u).join(".local").join("share").join(app_dir_name))
}

/// Never falls back to `.` (CWD hijacking) when `HOME` / `USERPROFILE` is absent (`C-04`).
fn default_home_directory() -> PathBuf {
    #[cfg(windows)]
    {
        if let Some(profile) = non_empty_env("USERPROFILE") {
            return PathBuf::from(profile);
        }
        if let (Some(drive), Some(path)) = (non_empty_env("HOMEDRIVE"), non_empty_env("HOMEPATH")) {
            return PathBuf::from(format!("{drive}{path}"));
        }
        if let Some(home) = non_empty_env("HOME") {
            return PathBuf::from(home);
        }
        return std::env::temp_dir();
    }
    #[cfg(not(windows))]
    {
        non_empty_env("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir)
    }
}

/// Resolves the default Maitils configuration directory from the current process environment.
pub fn default_config_directory() -> PathBuf {
    let app_dir = resolved_app_dir_name();
    let xdg = non_empty_env("XDG_CONFIG_HOME");
    #[cfg(windows)]
    {
        let appdata = non_empty_env("APPDATA");
        let userprofile = non_empty_env("USERPROFILE");
        return resolve_windows_config_dir(
            xdg.as_deref(),
            appdata.as_deref(),
            userprofile.as_deref(),
            &app_dir,
        )
        .unwrap_or_else(|| std::env::temp_dir().join(&app_dir));
    }
    #[cfg(not(windows))]
    {
        let home = default_home_directory();
        config_directory_with_app_dir(xdg.as_deref(), &home, &app_dir)
    }
}

/// Resolves the Maitils data directory using an explicit app subdirectory name.
pub fn data_directory_with_app_dir(
    xdg_data_home: Option<&str>,
    home_dir: &Path,
    app_dir_name: &str,
) -> PathBuf {
    let base = match xdg_data_home.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => expand_tilde(raw, home_dir),
        None => home_dir.join(".local").join("share"),
    };
    base.join(app_dir_name)
}

/// Resolves the Maitils data directory using optional `$XDG_DATA_HOME` override and home directory.
pub fn data_directory(xdg_data_home: Option<&str>, home_dir: &Path) -> PathBuf {
    data_directory_with_app_dir(xdg_data_home, home_dir, APP_DIR_NAME)
}

/// Resolves the default Maitils data directory from the current process environment.
pub fn default_data_directory() -> PathBuf {
    let app_dir = resolved_app_dir_name();
    let xdg = non_empty_env("XDG_DATA_HOME");
    #[cfg(windows)]
    {
        let localappdata = non_empty_env("LOCALAPPDATA");
        let userprofile = non_empty_env("USERPROFILE");
        return resolve_windows_data_dir(
            xdg.as_deref(),
            localappdata.as_deref(),
            userprofile.as_deref(),
            &app_dir,
        )
        .unwrap_or_else(|| std::env::temp_dir().join(&app_dir));
    }
    #[cfg(not(windows))]
    {
        let home = default_home_directory();
        data_directory_with_app_dir(xdg.as_deref(), &home, &app_dir)
    }
}

/// Returns the path to `general.toml` inside `config_dir`.
pub fn general_config_path(config_dir: &Path) -> PathBuf {
    config_dir.join(GENERAL_CONFIG_FILE_NAME)
}

/// Returns the path to the `modules/` subdirectory inside `config_dir`.
pub fn modules_directory(config_dir: &Path) -> PathBuf {
    config_dir.join(MODULES_DIR_NAME)
}

/// Returns the path to an individual module's TOML file (`<config_dir>/modules/<id>.toml`).
pub fn module_config_path(config_dir: &Path, id: ModuleId) -> PathBuf {
    modules_directory(config_dir).join(format!("{}.toml", id.as_str()))
}

/// Returns the legacy single-file config path (`<config_dir>/config.toml`).
pub fn legacy_config_path(config_dir: &Path) -> PathBuf {
    config_dir.join(LEGACY_CONFIG_FILE_NAME)
}

/// Returns the legacy `modules/music-action.toml` path kept for automatic migration to `music-hook.toml`.
pub fn legacy_music_action_module_path(config_dir: &Path) -> PathBuf {
    modules_directory(config_dir).join("music-action.toml")
}

/// Returns the legacy `modules/muactln.toml` path kept for automatic migration to `music-hook.toml`.
pub fn legacy_muactln_module_path(config_dir: &Path) -> PathBuf {
    modules_directory(config_dir).join("muactln.toml")
}

/// Returns the clipboard data directory (`<data_dir>/clipboard`).
pub fn clipboard_data_directory(data_dir: &Path) -> PathBuf {
    data_dir.join("clipboard")
}

/// Returns the capped image blob directory (`<data_dir>/clipboard/blobs`).
pub fn clipboard_blobs_directory(data_dir: &Path) -> PathBuf {
    clipboard_data_directory(data_dir).join("blobs")
}

/// Returns the clipboard metadata history JSON path (`<data_dir>/clipboard/history.json`).
pub fn clipboard_history_path(data_dir: &Path) -> PathBuf {
    clipboard_data_directory(data_dir).join("history.json")
}

/// Returns the installed plugin bundles directory (`<data_dir>/plugins`).
pub fn plugins_directory(data_dir: &Path) -> PathBuf {
    data_dir.join("plugins")
}

/// Expands a leading `~`, `~/`, or `~\` prefix relative to `home_dir`.
fn expand_tilde(raw: &str, home_dir: &Path) -> PathBuf {
    if raw == "~" {
        return home_dir.to_path_buf();
    }
    if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        return home_dir.join(rest);
    }
    PathBuf::from(raw)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_per_module_xdg_paths() {
        let home = Path::new("/Users/tester");

        let default_dir = config_directory(None, home);
        assert_eq!(default_dir, PathBuf::from("/Users/tester/.config/maitils"));
        assert_eq!(
            general_config_path(&default_dir),
            PathBuf::from("/Users/tester/.config/maitils/general.toml")
        );
        assert_eq!(
            module_config_path(&default_dir, ModuleId::Muactln),
            PathBuf::from("/Users/tester/.config/maitils/modules/music-hook.toml")
        );
        assert_eq!(
            legacy_music_action_module_path(&default_dir),
            PathBuf::from("/Users/tester/.config/maitils/modules/music-action.toml")
        );
        assert_eq!(
            legacy_muactln_module_path(&default_dir),
            PathBuf::from("/Users/tester/.config/maitils/modules/muactln.toml")
        );
        assert_eq!(
            module_config_path(&default_dir, ModuleId::SuperKey),
            PathBuf::from("/Users/tester/.config/maitils/modules/superkey.toml")
        );
        assert_eq!(
            module_config_path(&default_dir, ModuleId::Clipboard),
            PathBuf::from("/Users/tester/.config/maitils/modules/clipboard.toml")
        );

        let default_data = data_directory(None, home);
        assert_eq!(
            default_data,
            PathBuf::from("/Users/tester/.local/share/maitils")
        );
        assert_eq!(
            clipboard_history_path(&default_data),
            PathBuf::from("/Users/tester/.local/share/maitils/clipboard/history.json")
        );
        assert_eq!(
            clipboard_blobs_directory(&default_data),
            PathBuf::from("/Users/tester/.local/share/maitils/clipboard/blobs")
        );
        assert_eq!(
            plugins_directory(&default_data),
            PathBuf::from("/Users/tester/.local/share/maitils/plugins")
        );

        assert_eq!(
            config_directory_with_app_dir(None, home, "maitils-dev"),
            PathBuf::from("/Users/tester/.config/maitils-dev")
        );
        assert_eq!(
            data_directory_with_app_dir(None, home, "maitils-dev"),
            PathBuf::from("/Users/tester/.local/share/maitils-dev")
        );
    }

    #[test]
    fn resolves_windows_dirs_and_backslash_tilde() {
        assert_eq!(
            expand_tilde("~\\configs", Path::new("C:\\Users\\Alice")),
            Path::new("C:\\Users\\Alice").join("configs")
        );
        assert_eq!(
            resolve_windows_config_dir(
                None,
                Some("C:\\Users\\Alice\\AppData\\Roaming"),
                Some("C:\\Users\\Alice"),
                "maitils"
            ),
            Some(PathBuf::from("C:\\Users\\Alice\\AppData\\Roaming").join("maitils"))
        );
        assert_eq!(
            resolve_windows_config_dir(
                Some("D:\\cfg"),
                Some("C:\\Users\\Alice\\AppData\\Roaming"),
                Some("C:\\Users\\Alice"),
                "maitils"
            ),
            Some(PathBuf::from("D:\\cfg").join("maitils"))
        );
        assert_eq!(
            resolve_windows_config_dir(None, None, Some("C:\\Users\\Alice"), "maitils"),
            Some(PathBuf::from("C:\\Users\\Alice").join(".config").join("maitils"))
        );
        assert_eq!(
            resolve_windows_data_dir(
                None,
                Some("C:\\Users\\Alice\\AppData\\Local"),
                Some("C:\\Users\\Alice"),
                "maitils"
            ),
            Some(PathBuf::from("C:\\Users\\Alice\\AppData\\Local").join("maitils"))
        );
        assert_eq!(resolve_windows_config_dir(None, None, None, "maitils"), None);
    }
}
