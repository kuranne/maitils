//! Atomic per-module TOML file store backed by an XDG configuration directory.

use std::collections::hash_map::RandomState;
use std::fs::{self, OpenOptions};
use std::hash::{BuildHasher, Hasher};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static NEXT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Returns an unpredictable `<pid>.<seq>.<rand>` suffix for sibling temp/staging paths.
pub(crate) fn unique_temp_suffix() -> String {
    let pid = std::process::id();
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let mut hasher = RandomState::new().build_hasher();
    hasher.write_u32(pid);
    hasher.write_u64(seq);
    hasher.write_u128(nanos);
    format!("{pid}.{seq}.{:016x}", hasher.finish())
}

use crate::clipboard::ClipboardConfig;
use crate::modules::ModuleId;
use crate::superkey::SuperKeyConfig;

use super::model::{GeneralConfig, LegacyConfigFile, MuactlnConfig};
use super::xdg::{
    general_config_path, legacy_config_path, legacy_muactln_module_path,
    legacy_music_action_module_path, module_config_path, modules_directory,
};

/// Manages independent TOML files (`general.toml`, `modules/<id>.toml`) with atomic writes.
#[derive(Debug, Clone)]
pub struct ConfigStore {
    config_dir: PathBuf,
    general_path: PathBuf,
    muactln_path: PathBuf,
    superkey_path: PathBuf,
    clipboard_path: PathBuf,
    general: GeneralConfig,
    muactln: MuactlnConfig,
    superkey: SuperKeyConfig,
    clipboard: ClipboardConfig,
    last_error: Option<String>,
    last_saved_unix_ms: Option<u64>,
}

impl ConfigStore {
    /// Opens a per-module store rooted at `config_dir`, migrating legacy `config.toml` when present.
    pub fn open(config_dir: PathBuf) -> Self {
        let general_path = general_config_path(&config_dir);
        let muactln_path = module_config_path(&config_dir, ModuleId::Muactln);
        let superkey_path = module_config_path(&config_dir, ModuleId::SuperKey);
        let clipboard_path = module_config_path(&config_dir, ModuleId::Clipboard);
        let mut store = Self {
            config_dir,
            general_path,
            muactln_path,
            superkey_path,
            clipboard_path,
            general: GeneralConfig::default(),
            muactln: MuactlnConfig::default(),
            superkey: SuperKeyConfig::default(),
            clipboard: ClipboardConfig::default(),
            last_error: None,
            last_saved_unix_ms: None,
        };

        store.bootstrap_general();
        store.bootstrap_muactln();
        store.bootstrap_superkey();
        store.bootstrap_clipboard();
        store
    }

    /// Returns the root Maitils XDG configuration directory.
    pub fn config_dir(&self) -> &Path {
        &self.config_dir
    }

    /// Returns the filesystem path to `general.toml`.
    pub fn general_path(&self) -> &Path {
        &self.general_path
    }

    /// Returns the filesystem path to `modules/muactln.toml`.
    pub fn muactln_path(&self) -> &Path {
        &self.muactln_path
    }

    /// Returns the filesystem path to `modules/superkey.toml`.
    pub fn superkey_path(&self) -> &Path {
        &self.superkey_path
    }

    /// Returns the filesystem path to `modules/clipboard.toml`.
    pub fn clipboard_path(&self) -> &Path {
        &self.clipboard_path
    }

    /// Returns the active global configuration snapshot.
    pub fn general(&self) -> &GeneralConfig {
        &self.general
    }

    /// Returns the active `Muactln` configuration snapshot.
    pub fn muactln(&self) -> &MuactlnConfig {
        &self.muactln
    }

    /// Returns the active `Super Key` configuration snapshot.
    pub fn superkey(&self) -> &SuperKeyConfig {
        &self.superkey
    }

    /// Returns the active `Clipboard` configuration snapshot.
    pub fn clipboard(&self) -> &ClipboardConfig {
        &self.clipboard
    }

    /// Returns the most recent load or save error message, if any.
    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    /// Returns the Unix timestamp in milliseconds of the last successful write.
    pub fn last_saved_unix_ms(&self) -> Option<u64> {
        self.last_saved_unix_ms
    }

    /// Reloads all per-module TOML files, returning `Ok(true)` if any value changed.
    pub fn reload_all(&mut self) -> Result<bool, String> {
        let mut errors = Vec::new();
        let mut changed = false;

        if self.general_path.exists() {
            match read_and_parse(&self.general_path, GeneralConfig::from_toml_str) {
                Ok(parsed) => {
                    if parsed != self.general {
                        self.general = parsed;
                        changed = true;
                    }
                }
                Err(err) => errors.push(err),
            }
        }

        if self.muactln_path.exists() {
            match read_and_parse(&self.muactln_path, MuactlnConfig::from_toml_str) {
                Ok(parsed) => {
                    if parsed != self.muactln {
                        self.muactln = parsed;
                        changed = true;
                    }
                }
                Err(err) => errors.push(err),
            }
        }

        if self.superkey_path.exists() {
            match read_and_parse(&self.superkey_path, SuperKeyConfig::from_toml_str) {
                Ok(parsed) => {
                    if parsed != self.superkey {
                        self.superkey = parsed;
                        changed = true;
                    }
                }
                Err(err) => errors.push(err),
            }
        }

        if self.clipboard_path.exists() {
            match read_and_parse(&self.clipboard_path, ClipboardConfig::from_toml_str) {
                Ok(parsed) => {
                    if parsed != self.clipboard {
                        self.clipboard = parsed;
                        changed = true;
                    }
                }
                Err(err) => errors.push(err),
            }
        }

        if errors.is_empty() {
            self.last_error = None;
            Ok(changed)
        } else {
            let combined = errors.join("\n");
            self.last_error = Some(combined.clone());
            Err(combined)
        }
    }

    /// Atomically writes `general.toml`.
    pub fn save_general(&mut self, config: GeneralConfig) -> Result<(), String> {
        let serialized = config
            .to_toml_string()
            .map_err(|err| format!("Failed to serialize general.toml: {err}"))?;
        if let Err(err) = atomic_write(&self.general_path, &serialized) {
            self.last_error = Some(err.clone());
            return Err(err);
        }
        self.general = config;
        self.last_error = None;
        self.last_saved_unix_ms = current_unix_ms();
        Ok(())
    }

    /// Resolves `<config_dir>/modules/<author>/<plugin>.toml` for a scoped `<author>/<plugin>` ID.
    pub fn plugin_config_path_in(config_dir: &Path, plugin_id: &str) -> Result<PathBuf, String> {
        let (author, name) = maitils_plugin_sdk::parse_scoped_plugin_id(plugin_id)?;
        Ok(modules_directory(config_dir)
            .join(author)
            .join(format!("{name}.toml")))
    }

    /// Reads `<config_dir>/modules/<author>/<plugin>.toml` directly without opening unrelated core TOMLs.
    pub fn read_plugin_config_file(
        config_dir: &Path,
        plugin_id: &str,
    ) -> Result<(PathBuf, serde_json::Value), String> {
        let path = Self::plugin_config_path_in(config_dir, plugin_id)?;
        if !path.exists() {
            return Ok((path, serde_json::Value::Object(serde_json::Map::new())));
        }
        let raw = fs::read_to_string(&path)
            .map_err(|err| format!("Failed to read {}: {err}", path.display()))?;
        let toml_val: toml::Value = toml::from_str(&raw)
            .map_err(|err| format!("Invalid TOML in {}: {err}", path.display()))?;
        let json_val = serde_json::to_value(toml_val)
            .map_err(|err| format!("Failed to convert TOML to JSON for {plugin_id}: {err}"))?;
        Ok((path, json_val))
    }

    /// Atomically writes a plugin config TOML directly without opening unrelated core TOMLs.
    pub fn write_plugin_config_file(
        config_dir: &Path,
        plugin_id: &str,
        value: &serde_json::Value,
    ) -> Result<PathBuf, String> {
        let path = Self::plugin_config_path_in(config_dir, plugin_id)?;
        let cleaned = strip_json_nulls(value);
        let toml_val: toml::Value = serde_json::from_value(cleaned)
            .map_err(|err| format!("Failed to convert config to TOML for {plugin_id}: {err}"))?;
        let body = toml::to_string_pretty(&toml_val)
            .map_err(|err| format!("Failed to serialize {plugin_id}.toml: {err}"))?;
        let content = format!(
            "# Maitils plugin configuration for {plugin_id}.\n# Edits saved to this file take effect immediately.\n\n{body}"
        );
        atomic_write(&path, &content)?;
        Ok(path)
    }

    /// Resolves `<config_dir>/modules/<author>/<plugin>.toml` for a scoped `<author>/<plugin>` ID.
    pub fn plugin_config_path(&self, plugin_id: &str) -> Result<PathBuf, String> {
        Self::plugin_config_path_in(&self.config_dir, plugin_id)
    }

    /// Reads `<config_dir>/modules/<author>/<plugin>.toml` as a JSON object (returning `{}` when absent).
    pub fn read_plugin_config_json(
        &self,
        plugin_id: &str,
    ) -> Result<(PathBuf, serde_json::Value), String> {
        Self::read_plugin_config_file(&self.config_dir, plugin_id)
    }

    /// Atomically writes a JSON object (stripping nulls) into `<config_dir>/modules/<plugin_id>.toml`.
    pub fn write_plugin_config_json(
        &mut self,
        plugin_id: &str,
        value: &serde_json::Value,
    ) -> Result<PathBuf, String> {
        let path = Self::write_plugin_config_file(&self.config_dir, plugin_id, value)?;
        self.last_saved_unix_ms = current_unix_ms();
        Ok(path)
    }

    /// Sanitizes and atomically writes `modules/music-hook.toml` without touching other files.
    pub fn save_muactln(&mut self, config: MuactlnConfig) -> Result<(), String> {
        let sanitized = config.sanitized();
        let serialized = sanitized
            .to_toml_string()
            .map_err(|err| format!("Failed to serialize music-hook.toml: {err}"))?;
        if let Err(err) = atomic_write(&self.muactln_path, &serialized) {
            self.last_error = Some(err.clone());
            return Err(err);
        }
        self.muactln = sanitized;
        self.last_error = None;
        self.last_saved_unix_ms = current_unix_ms();
        Ok(())
    }

    /// Sanitizes and atomically writes `modules/superkey.toml` without touching other files.
    pub fn save_superkey(&mut self, config: SuperKeyConfig) -> Result<(), String> {
        let sanitized = config.sanitized();
        let serialized = sanitized
            .to_toml_string()
            .map_err(|err| format!("Failed to serialize superkey.toml: {err}"))?;
        if let Err(err) = atomic_write(&self.superkey_path, &serialized) {
            self.last_error = Some(err.clone());
            return Err(err);
        }
        self.superkey = sanitized;
        self.last_error = None;
        self.last_saved_unix_ms = current_unix_ms();
        Ok(())
    }

    /// Sanitizes and atomically writes `modules/clipboard.toml` without touching other files.
    pub fn save_clipboard(&mut self, config: ClipboardConfig) -> Result<(), String> {
        let sanitized = config.sanitized();
        let serialized = sanitized
            .to_toml_string()
            .map_err(|err| format!("Failed to serialize clipboard.toml: {err}"))?;
        if let Err(err) = atomic_write(&self.clipboard_path, &serialized) {
            self.last_error = Some(err.clone());
            return Err(err);
        }
        self.clipboard = sanitized;
        self.last_error = None;
        self.last_saved_unix_ms = current_unix_ms();
        Ok(())
    }

    /// Loads `general.toml` when present or bootstraps a default file.
    fn bootstrap_general(&mut self) {
        if self.general_path.exists() {
            match read_and_parse(&self.general_path, GeneralConfig::from_toml_str) {
                Ok(parsed) => self.general = parsed,
                Err(err) => self.record_error(err),
            }
            return;
        }
        if let Err(err) = self.save_general(GeneralConfig::default()) {
            self.record_error(err);
        }
    }

    /// Loads `modules/music-hook.toml`, migrates legacy `music-action.toml`, `muactln.toml`, or `config.toml` if present, or writes defaults.
    fn bootstrap_muactln(&mut self) {
        if self.muactln_path.exists() {
            match read_and_parse(&self.muactln_path, MuactlnConfig::from_toml_str) {
                Ok(parsed) => self.muactln = parsed,
                Err(err) => self.record_error(err),
            }
            return;
        }

        let legacy_music_action = legacy_music_action_module_path(&self.config_dir);
        let legacy_module = legacy_muactln_module_path(&self.config_dir);
        let legacy_path = legacy_config_path(&self.config_dir);
        let initial = if legacy_music_action.exists() {
            match read_and_parse(&legacy_music_action, MuactlnConfig::from_toml_str) {
                Ok(parsed) => parsed,
                Err(err) => {
                    self.record_error(err);
                    MuactlnConfig::default()
                }
            }
        } else if legacy_module.exists() {
            match read_and_parse(&legacy_module, MuactlnConfig::from_toml_str) {
                Ok(parsed) => migrate_legacy_wallpaper_machine(parsed),
                Err(err) => {
                    self.record_error(err);
                    MuactlnConfig::default()
                }
            }
        } else if legacy_path.exists() {
            // Preserve user settings when upgrading from the earlier single-file config.toml layout.
            read_legacy_muactln(&legacy_path)
                .map(migrate_legacy_wallpaper_machine)
                .unwrap_or_default()
        } else {
            MuactlnConfig::default()
        };

        if let Err(err) = self.save_muactln(initial) {
            self.record_error(err);
        }
    }

    /// Loads `modules/superkey.toml` when present or bootstraps a default file.
    fn bootstrap_superkey(&mut self) {
        if self.superkey_path.exists() {
            match read_and_parse(&self.superkey_path, SuperKeyConfig::from_toml_str) {
                Ok(parsed) => self.superkey = parsed,
                Err(err) => self.record_error(err),
            }
            return;
        }
        if let Err(err) = self.save_superkey(SuperKeyConfig::default()) {
            self.record_error(err);
        }
    }

    /// Loads `modules/clipboard.toml` when present or bootstraps a default file.
    fn bootstrap_clipboard(&mut self) {
        if self.clipboard_path.exists() {
            match read_and_parse(&self.clipboard_path, ClipboardConfig::from_toml_str) {
                Ok(parsed) => self.clipboard = parsed,
                Err(err) => self.record_error(err),
            }
            return;
        }
        if let Err(err) = self.save_clipboard(ClipboardConfig::default()) {
            self.record_error(err);
        }
    }

    /// Appends a startup error without discarding earlier messages from another file.
    fn record_error(&mut self, message: String) {
        match &mut self.last_error {
            Some(existing) => {
                existing.push('\n');
                existing.push_str(&message);
            }
            None => self.last_error = Some(message),
        }
    }
}

/// Reads UTF-8 text from `path` and parses it via `parse`, keeping the file intact on failure.
fn read_and_parse<T, E, F>(path: &Path, parse: F) -> Result<T, String>
where
    E: std::fmt::Display,
    F: FnOnce(&str) -> Result<T, E>,
{
    let raw = fs::read_to_string(path)
        .map_err(|err| format!("Failed to read {}: {err}", path.display()))?;
    parse(&raw).map_err(|err| format!("Invalid TOML in {}: {err}", path.display()))
}

/// Attempts to import `[modules.muactln]` from a legacy single-file `config.toml`.
fn read_legacy_muactln(path: &Path) -> Option<MuactlnConfig> {
    let raw = fs::read_to_string(path).ok()?;
    let legacy: LegacyConfigFile = toml::from_str(&raw).ok()?;
    legacy.modules.muactln.map(MuactlnConfig::sanitized)
}

/// Preserves legacy WallpaperMachine configs by expanding bare IDs and adding `app.wallpapermachine`
/// to `required_running_apps` when the watch list is empty.
fn migrate_legacy_wallpaper_machine(mut config: MuactlnConfig) -> MuactlnConfig {
    let mut uses_wallpaper_machine = false;
    for url in [&mut config.play_url, &mut config.pause_url] {
        let trimmed = url.trim();
        if !trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_digit()) {
            *url = format!("wallpapermachine://apply?id={trimmed}");
            uses_wallpaper_machine = true;
        } else if trimmed
            .to_ascii_lowercase()
            .starts_with("wallpapermachine://")
        {
            uses_wallpaper_machine = true;
        }
    }
    if uses_wallpaper_machine && config.required_running_apps.is_empty() {
        config
            .required_running_apps
            .push("app.wallpapermachine".to_string());
    }
    config
}

/// Writes `bytes` to a unique sibling temp file, calls `sync_all()`, and atomically renames
/// it over `target` (with brief backoff retries on Windows sharing/AV locks).
pub(crate) fn atomic_write_file(
    target: &Path,
    bytes: &[u8],
    private_mode: bool,
) -> Result<(), String> {
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("Failed to create directory {}: {err}", parent.display()))?;
    }

    let tmp_name = format!(
        ".{}.tmp.{}",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("config.toml"),
        unique_temp_suffix()
    );
    let tmp_path = target.with_file_name(tmp_name);

    let write_res = (|| -> Result<(), String> {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        if private_mode {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts
            .open(&tmp_path)
            .map_err(|err| format!("Failed to create temp file {}: {err}", tmp_path.display()))?;
        file.write_all(bytes)
            .map_err(|err| format!("Failed to write temp file {}: {err}", tmp_path.display()))?;
        file.sync_all()
            .map_err(|err| format!("Failed to sync temp file {}: {err}", tmp_path.display()))?;
        #[cfg(unix)]
        if private_mode {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))
                .map_err(|err| format!("Failed to set permissions on {}: {err}", tmp_path.display()))?;
        }
        Ok(())
    })();

    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    let mut last_err = None;
    #[cfg(windows)]
    let attempts = 5;
    #[cfg(not(windows))]
    let attempts = 1;

    for attempt in 0..attempts {
        match fs::rename(&tmp_path, target) {
            Ok(()) => return Ok(()),
            Err(err) => {
                #[cfg(windows)]
                if err.kind() == std::io::ErrorKind::PermissionDenied && attempt + 1 < attempts {
                    std::thread::sleep(std::time::Duration::from_millis(10u64 << attempt));
                    last_err = Some(err);
                    continue;
                }
                let _ = attempt;
                last_err = Some(err);
                break;
            }
        }
    }

    let _ = fs::remove_file(&tmp_path);
    let err = last_err.unwrap_or_else(|| std::io::Error::other("rename failed"));
    Err(format!("Failed to replace {}: {err}", target.display()))
}

/// Writes `content` to a sibling temp file and atomically renames it over `target`.
fn atomic_write(target: &Path, content: &str) -> Result<(), String> {
    atomic_write_file(target, content.as_bytes(), false)
}

/// Removes `null` entries from JSON objects/arrays so `toml::Value` serialization succeeds cleanly.
fn strip_json_nulls(value: &serde_json::Value) -> serde_json::Value {
    match value {
        serde_json::Value::Object(map) => {
            let mut next = serde_json::Map::new();
            for (key, val) in map {
                if !val.is_null() {
                    next.insert(key.clone(), strip_json_nulls(val));
                }
            }
            serde_json::Value::Object(next)
        }
        serde_json::Value::Array(items) => serde_json::Value::Array(
            items
                .iter()
                .filter(|item| !item.is_null())
                .map(strip_json_nulls)
                .collect(),
        ),
        other => other.clone(),
    }
}

/// Returns the current wall-clock time as Unix epoch milliseconds.
fn current_unix_ms() -> Option<u64> {
    let duration = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    u64::try_from(duration.as_millis()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        std::env::temp_dir().join(format!("maitils-store-{tag}-{}-{nanos}", std::process::id()))
    }

    #[test]
    fn bootstraps_separate_files_and_detects_reload_changes() {
        let dir = temp_dir("bootstrap");
        let mut store = ConfigStore::open(dir.clone());
        assert!(store.general_path().exists());
        assert_eq!(store.general().effective_registry_urls().len(), 1);

        let mut gen = store.general().clone();
        gen.plugin_registry_urls = vec![
            "https://example.com/custom.json".into(),
            gen.plugin_registry_url.clone(),
            "  ".into(),
        ];
        assert_eq!(
            gen.effective_registry_urls(),
            vec![
                gen.plugin_registry_url.clone(),
                "https://example.com/custom.json".to_string(),
            ]
        );

        let (_, empty_cfg) = store
            .read_plugin_config_json("kuranne/keep-awake")
            .expect("missing returns empty object");
        assert_eq!(empty_cfg, serde_json::json!({}));

        let sample = serde_json::json!({
            "enabled": true,
            "duration_minutes": 30,
            "ignored": null,
            "tags": ["work", null]
        });
        let saved_path = store
            .write_plugin_config_json("kuranne/keep-awake", &sample)
            .expect("write plugin config");
        assert!(saved_path.ends_with("modules/kuranne/keep-awake.toml"));
        assert!(saved_path.exists());
        let (_, loaded) = store
            .read_plugin_config_json("kuranne/keep-awake")
            .expect("read back");
        assert_eq!(loaded["enabled"], serde_json::json!(true));
        assert_eq!(loaded["duration_minutes"], serde_json::json!(30));
        assert_eq!(loaded["tags"], serde_json::json!(["work"]));
        assert!(store.plugin_config_path("../escape").is_err());
        assert!(store.plugin_config_path("unscoped").is_err());
        assert!(store.muactln_path().exists());
        assert!(store.superkey_path().exists());
        assert!(store.clipboard_path().exists());
        assert!(store.last_error().is_none());

        assert_eq!(store.reload_all().expect("unchanged reload"), false);

        let clip_disk = fs::read_to_string(store.clipboard_path()).expect("read clipboard");
        let clip_edited = clip_disk.replace("max_history = 200", "max_history = 350");
        fs::write(store.clipboard_path(), clip_edited).expect("write clipboard");
        assert_eq!(store.reload_all().expect("clipboard reload"), true);
        assert_eq!(store.clipboard().max_history, 350);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn migrates_legacy_config_toml_without_deleting_it() {
        let dir = temp_dir("migrate");
        fs::create_dir_all(&dir).expect("mkdir");
        let legacy_path = legacy_config_path(&dir);
        let legacy_content = r#"
[general]

[modules.muactln]
enabled = false
play_url = "shortcuts://run-shortcut?name=Migrated"
pause_delay = 7.5
app_whitelist = ["com.apple.Music"]
website_whitelist = ["youtube.com"]
"#;
        fs::write(&legacy_path, legacy_content).expect("write legacy");

        let store = ConfigStore::open(dir.clone());
        assert!(store.muactln_path().exists());
        assert!(store.superkey_path().exists());
        assert!(store.clipboard_path().exists());
        assert!(legacy_path.exists());
        assert!(!store.muactln().enabled);
        assert_eq!(store.muactln().play_url, "shortcuts://run-shortcut?name=Migrated");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn preserves_broken_module_toml_on_reload() {
        let dir = temp_dir("broken");
        let mut store = ConfigStore::open(dir.clone());
        let broken = "play_delay = not_a_number\n";
        fs::write(store.muactln_path(), broken).expect("write broken");

        assert!(store.reload_all().is_err());
        assert!(store.last_error().is_some());
        assert_eq!(fs::read_to_string(store.muactln_path()).expect("read"), broken);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn migrates_muactln_toml_to_music_action_with_watch_list() {
        let dir = temp_dir("migrate-watch");
        let legacy_mod = legacy_muactln_module_path(&dir);
        fs::create_dir_all(legacy_mod.parent().expect("parent")).expect("mkdir");
        let old_toml = r#"
enabled = true
play_url = "3837239839"
pause_url = "wallpapermachine://apply?id=2718086334"
app_whitelist = ["com.spotify.client"]
"#;
        fs::write(&legacy_mod, old_toml).expect("write old module");

        let store = ConfigStore::open(dir.clone());
        assert!(store.muactln_path().ends_with("modules/music-hook.toml"));
        assert!(store.muactln_path().exists());
        assert!(legacy_mod.exists());
        assert_eq!(
            store.muactln().play_url,
            "wallpapermachine://apply?id=3837239839"
        );
        assert_eq!(
            store.muactln().required_running_apps,
            vec!["app.wallpapermachine".to_string()]
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn migrates_music_action_toml_to_music_hook_without_deleting_legacy() {
        let dir = temp_dir("migrate-music-action");
        let legacy_mod = legacy_music_action_module_path(&dir);
        fs::create_dir_all(legacy_mod.parent().expect("parent")).expect("mkdir");
        let old_toml = r#"
enabled = false
play_url = "shortcuts://run-shortcut?name=Hook"
app_whitelist = ["com.spotify.client"]
"#;
        fs::write(&legacy_mod, old_toml).expect("write legacy music-action.toml");

        let store = ConfigStore::open(dir.clone());
        assert!(store.muactln_path().ends_with("modules/music-hook.toml"));
        assert!(store.muactln_path().exists());
        assert!(legacy_mod.exists());
        assert!(!store.muactln().enabled);
        assert_eq!(store.muactln().play_url, "shortcuts://run-shortcut?name=Hook");
        assert_eq!(
            fs::read_to_string(&legacy_mod).expect("read legacy"),
            old_toml
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn resolves_two_level_scoped_plugin_config_paths_cleanly() {
        let dir = temp_dir("scoped-path");
        let mut store = ConfigStore::open(dir.clone());
        let saved = store
            .write_plugin_config_json("kuranne/agent-noti", &serde_json::json!({ "enabled": true }))
            .expect("write scoped config");
        assert!(saved.ends_with("modules/kuranne/agent-noti.toml"));
        assert!(saved.exists());
        let (_, loaded) = store
            .read_plugin_config_json("kuranne/agent-noti")
            .expect("read scoped config");
        assert_eq!(loaded["enabled"], serde_json::json!(true));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn concurrent_direct_plugin_config_writes_do_not_collide() {
        use std::sync::Arc;
        use std::thread;

        let dir = Arc::new(temp_dir("concurrent-atomic"));
        let mut handles = Vec::new();
        for i in 0..8usize {
            let d = Arc::clone(&dir);
            handles.push(thread::spawn(move || {
                for j in 0..10usize {
                    let payload = serde_json::json!({ "worker": i, "iter": j });
                    ConfigStore::write_plugin_config_file(&d, "kuranne/atomic-test", &payload)
                        .expect("atomic write should succeed without temp collision");
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        let (_, final_val) =
            ConfigStore::read_plugin_config_file(&dir, "kuranne/atomic-test").expect("read back");
        assert!(final_val.get("worker").is_some());

        // Confirm unique_temp_suffix emits distinct unpredictable suffixes.
        let s1 = unique_temp_suffix();
        let s2 = unique_temp_suffix();
        assert_ne!(s1, s2);
        assert_eq!(s1.split('.').count(), 3);

        let _ = fs::remove_dir_all(&*dir);
    }
}
