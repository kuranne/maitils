//! Verified installation, ABI validation, listing, and removal of `.maitilsplugin` bundles.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};
use tar::{Archive, EntryType};

use std::collections::BTreeSet;
use maitils_plugin_sdk::{parse_scoped_plugin_id, validate_contribution_id};

use super::model::{parse_manifest_toml, InstalledPluginInfo, PluginManifest, PLUGIN_API_VERSION};

const MAX_PLUGIN_FILE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_PLUGIN_ARCHIVE_BYTES: u64 = 128 * 1024 * 1024;
const MAX_PLUGIN_ARCHIVE_ENTRIES: usize = 2048;
const MAX_PLUGIN_ARCHIVE_DEPTH: usize = 16;

/// Manages installed `.maitilsplugin` bundles inside a dedicated data directory.
#[derive(Debug, Clone)]
pub struct PluginManager {
    plugins_dir: PathBuf,
}

impl PluginManager {
    /// Creates a plugin manager rooted at `plugins_dir` (usually `<data_dir>/plugins`).
    pub fn new(plugins_dir: PathBuf) -> Self {
        Self { plugins_dir }
    }

    /// Returns the filesystem directory containing installed `.maitilsplugin` bundles.
    pub fn plugins_dir(&self) -> &Path {
        &self.plugins_dir
    }

    /// Scans 2-level `<plugins_dir>/<author>/<plugin>.maitilsplugin` bundles containing a valid `manifest.toml`.
    pub fn list_installed(&self) -> Vec<InstalledPluginInfo> {
        let Ok(authors) = fs::read_dir(&self.plugins_dir) else {
            return Vec::new();
        };

        let mut plugins = Vec::new();
        for author_entry in authors.flatten() {
            let author_path = author_entry.path();
            if !author_path.is_dir() {
                continue;
            }
            let Some(author_name) = author_path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if author_name.starts_with('.') {
                continue;
            }
            let Ok(entries) = fs::read_dir(&author_path) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                if path.extension().and_then(|e| e.to_str()) != Some("maitilsplugin") {
                    continue;
                }
                let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                    continue;
                };
                let expected_id = format!("{author_name}/{stem}");
                let Some(manifest_path) = resolve_manifest_path(&path) else {
                    continue;
                };
                let Ok(raw) = fs::read_to_string(&manifest_path) else {
                    continue;
                };
                let Ok(manifest) = parse_manifest_toml(&raw) else {
                    continue;
                };
                if manifest.id != expected_id || parse_scoped_plugin_id(&manifest.id).is_err() {
                    continue;
                }
                if manifest.plugin_api_version != PLUGIN_API_VERSION {
                    continue;
                }
                if validate_manifest_paths(&manifest).is_err() {
                    continue;
                }
                if validate_manifest_contracts(&manifest).is_err() {
                    continue;
                }
                plugins.push(InstalledPluginInfo {
                    id: manifest.id.clone(),
                    version: manifest.version.clone(),
                    plugin_api_version: manifest.plugin_api_version,
                    bundle_path: path.to_string_lossy().into_owned(),
                    manifest,
                });
            }
        }
        plugins.sort_by(|a, b| a.id.cmp(&b.id));
        plugins
    }

    /// Verifies SHA-256, safely extracts a `.tar.gz` archive, checks `plugin_api_version`,
    /// and atomically installs `<author>/<plugin>.maitilsplugin` into `plugins_dir`.
    pub fn install_from_archive(
        &self,
        plugin_id: &str,
        archive_path: &Path,
        expected_sha256: &str,
    ) -> Result<InstalledPluginInfo, String> {
        let (author, name) = parse_scoped_plugin_id(plugin_id)?;
        let expected_hash = expected_sha256.trim().to_ascii_lowercase();
        if !is_valid_sha256_hex(&expected_hash) {
            return Err(
                "Missing or invalid SHA-256 checksum (expected 64 hex characters)".into(),
            );
        }
        let actual_hash = compute_sha256_hex(archive_path)?;
        if actual_hash != expected_hash {
            return Err(format!(
                "SHA-256 mismatch for {plugin_id}: expected {expected_hash}, got {actual_hash}"
            ));
        }

        fs::create_dir_all(&self.plugins_dir)
            .map_err(|err| format!("Failed to create plugins directory: {err}"))?;

        let staging_dir = self.plugins_dir.join(format!(
            ".staging-{author}--{name}-{}",
            crate::config::store::unique_temp_suffix()
        ));
        fs::create_dir(&staging_dir)
            .map_err(|err| format!("Failed to create plugin staging directory: {err}"))?;

        let install_result = (|| -> Result<InstalledPluginInfo, String> {
            extract_tar_gz_safely(archive_path, &staging_dir)?;

            let bundle_name = format!("{name}.maitilsplugin");
            let staged_bundle = staging_dir.join(&bundle_name);
            if !staged_bundle.is_dir() {
                return Err(format!("Archive is missing expected bundle {bundle_name}"));
            }

            let manifest_path = resolve_manifest_path(&staged_bundle)
                .ok_or_else(|| "Missing plugin manifest.toml".to_string())?;
            let raw_manifest = fs::read_to_string(&manifest_path)
                .map_err(|err| format!("Missing plugin manifest.toml: {err}"))?;
            let manifest = parse_manifest_toml(&raw_manifest)
                .map_err(|err| format!("Invalid plugin manifest.toml: {err}"))?;

            if manifest.id != plugin_id {
                return Err(format!(
                    "Plugin ID mismatch: expected {plugin_id}, manifest declares {}",
                    manifest.id
                ));
            }
            if manifest.plugin_api_version != PLUGIN_API_VERSION {
                return Err(format!(
                    "Incompatible plugin ABI for {plugin_id}: requires v{}, host supports v{PLUGIN_API_VERSION}",
                    manifest.plugin_api_version
                ));
            }
            if !manifest.supports_os(maitils_plugin_sdk::CURRENT_OS) {
                return Err(format!(
                    "Plugin {plugin_id} does not support {} (supported: {})",
                    maitils_plugin_sdk::CURRENT_OS,
                    manifest.platforms.join(", ")
                ));
            }
            validate_manifest_paths(&manifest)?;
            validate_manifest_contracts(&manifest)?;

            let author_dir = self.plugins_dir.join(author);
            fs::create_dir_all(&author_dir)
                .map_err(|err| format!("Failed to create author plugin directory: {err}"))?;
            let target_bundle = author_dir.join(&bundle_name);
            let backup_bundle = self.plugins_dir.join(format!(
                ".backup-{author}--{name}-{}",
                crate::config::store::unique_temp_suffix()
            ));
            if backup_bundle.exists() {
                let _ = fs::remove_dir_all(&backup_bundle);
            }

            let had_existing = target_bundle.exists();
            if had_existing {
                fs::rename(&target_bundle, &backup_bundle)
                    .map_err(|err| format!("Failed to stage previous bundle backup: {err}"))?;
            }

            if let Err(err) = fs::rename(&staged_bundle, &target_bundle) {
                if had_existing {
                    let _ = fs::rename(&backup_bundle, &target_bundle);
                }
                return Err(format!("Failed to activate plugin bundle: {err}"));
            }

            if had_existing {
                let _ = fs::remove_dir_all(&backup_bundle);
            }

            Ok(InstalledPluginInfo {
                id: manifest.id.clone(),
                version: manifest.version.clone(),
                plugin_api_version: manifest.plugin_api_version,
                bundle_path: target_bundle.to_string_lossy().into_owned(),
                manifest,
            })
        })();

        let _ = fs::remove_dir_all(&staging_dir);
        install_result
    }

    /// Removes `<author>/<plugin>.maitilsplugin` from disk without deleting user TOML config files.
    pub fn uninstall(&self, plugin_id: &str) -> Result<bool, String> {
        let (author, name) = parse_scoped_plugin_id(plugin_id)?;
        let author_dir = self.plugins_dir.join(author);
        let target_bundle = author_dir.join(format!("{name}.maitilsplugin"));
        if !target_bundle.exists() {
            return Ok(false);
        }
        fs::remove_dir_all(&target_bundle)
            .map_err(|err| format!("Failed to remove plugin {plugin_id}: {err}"))?;
        let _ = fs::remove_dir(&author_dir);
        Ok(true)
    }
}

/// Resolves `manifest.toml` from either macOS bundle layout or flat cross-platform layout.
pub fn resolve_manifest_path(bundle_dir: &Path) -> Option<PathBuf> {
    let macos_path = bundle_dir.join("Contents/Resources/manifest.toml");
    if macos_path.is_file() {
        return Some(macos_path);
    }
    let flat_path = bundle_dir.join("manifest.toml");
    if flat_path.is_file() {
        return Some(flat_path);
    }
    None
}

/// Validates that every generic contract entry uses a safe `contract_type`,
/// belongs strictly to `manifest.id`, and has no duplicate `(contract_type, id)` pairs.
pub fn validate_manifest_contracts(manifest: &PluginManifest) -> Result<(), String> {
    let mut seen: BTreeSet<(&str, &str)> = BTreeSet::new();
    for entry in &manifest.contracts {
        if !crate::bus::is_valid_contract_type(&entry.contract_type) {
            return Err(format!(
                "Invalid contract_type {:?} in plugin {}",
                entry.contract_type, manifest.id
            ));
        }
        validate_contribution_id(&manifest.id, &entry.id)?;
        if !seen.insert((entry.contract_type.as_str(), entry.id.as_str())) {
            return Err(format!(
                "Duplicate contract ({:?}, {:?}) in plugin {}",
                entry.contract_type, entry.id, manifest.id
            ));
        }
    }
    Ok(())
}

/// Streams a file through SHA-256 and returns its lowercase hex digest.
fn compute_sha256_hex(path: &Path) -> Result<String, String> {
    let mut file =
        File::open(path).map_err(|err| format!("Failed to open archive {}: {err}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 8192];
    loop {
        let count = file
            .read(&mut buf)
            .map_err(|err| format!("Failed to read archive {}: {err}", path.display()))?;
        if count == 0 {
            break;
        }
        hasher.update(&buf[..count]);
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        hex.push_str(&format!("{byte:02x}"));
    }
    Ok(hex)
}

/// Rejects Windows reserved device names, trailing dots/spaces, control chars, and forbidden chars (`M-03`).
fn is_windows_safe_component(name: &str) -> bool {
    if name.is_empty() || name.ends_with('.') || name.ends_with(' ') {
        return false;
    }
    if name.bytes().any(|b| {
        b < 0x20
            || b == 0x7f
            || matches!(b, b':' | b'*' | b'?' | b'"' | b'<' | b'>' | b'|' | b'/' | b'\\')
    }) {
        return false;
    }
    let stem = name.split('.').next().unwrap_or(name).to_ascii_uppercase();
    !matches!(
        stem.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

/// Validates that `name` is a single safe filename component without traversal or leading dashes.
pub(crate) fn is_safe_single_filename(name: &str) -> bool {
    if name.is_empty() || name.starts_with('-') || !is_windows_safe_component(name) {
        return false;
    }
    let mut comps = Path::new(name).components();
    matches!(comps.next(), Some(Component::Normal(_))) && comps.next().is_none()
}

/// Validates that `path` is a safe relative path containing only normal components.
fn is_safe_relative_subpath(path: &str) -> bool {
    if path.is_empty() || path.starts_with('-') || path.contains('\\') {
        return false;
    }
    let mut saw_component = false;
    for comp in Path::new(path).components() {
        match comp {
            Component::Normal(part) => {
                let Some(name) = part.to_str() else {
                    return false;
                };
                if !is_windows_safe_component(name) {
                    return false;
                }
                saw_component = true;
            }
            _ => return false,
        }
    }
    saw_component
}

/// Validates a reverse-DNS bundle identifier (no leading dashes, slashes, or empty segments).
fn is_valid_reverse_dns(id: &str) -> bool {
    if id.is_empty() || !id.contains('.') || id.starts_with('-') || id.starts_with('.') || id.ends_with('.') {
        return false;
    }
    id.split('.').all(|segment| {
        !segment.is_empty()
            && !segment.starts_with('-')
            && segment
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

fn is_valid_sha256_hex(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(crate) fn validate_manifest_paths(manifest: &PluginManifest) -> Result<(), String> {
    if !manifest.library.is_empty() && !is_safe_single_filename(&manifest.library) {
        return Err(format!("Unsafe plugin library filename: {:?}", manifest.library));
    }
    for (os, lib) in &manifest.native_ui {
        if !lib.is_empty() && !is_safe_single_filename(lib) {
            return Err(format!("Unsafe native_ui library filename for {os}: {lib:?}"));
        }
    }
    if let Some(appex) = &manifest.app_extension {
        if !is_safe_relative_subpath(&appex.companion_app) {
            return Err(format!("Unsafe app_extension.companion_app: {:?}", appex.companion_app));
        }
        if !is_safe_relative_subpath(&appex.appex_path) {
            return Err(format!("Unsafe app_extension.appex_path: {:?}", appex.appex_path));
        }
        if !is_valid_reverse_dns(&appex.bundle_id) {
            return Err(format!("Invalid app_extension.bundle_id: {:?}", appex.bundle_id));
        }
        if !appex.config_mirror_subdir.is_empty()
            && !is_safe_single_filename(&appex.config_mirror_subdir)
        {
            return Err(format!(
                "Unsafe app_extension.config_mirror_subdir: {:?}",
                appex.config_mirror_subdir
            ));
        }
        for extra in &appex.extra_extensions {
            if !is_safe_relative_subpath(&extra.appex_path) {
                return Err(format!("Unsafe extra_extensions.appex_path: {:?}", extra.appex_path));
            }
            if !is_valid_reverse_dns(&extra.bundle_id) {
                return Err(format!("Invalid extra_extensions.bundle_id: {:?}", extra.bundle_id));
            }
        }
    }
    Ok(())
}

/// Extracts a `.tar.gz` archive into `dest`, allowing only regular files and directories within `dest`.
fn extract_tar_gz_safely(archive_path: &Path, dest: &Path) -> Result<(), String> {
    let canonical_dest = fs::canonicalize(dest)
        .map_err(|err| format!("Failed to canonicalize staging directory: {err}"))?;
    let file = File::open(archive_path)
        .map_err(|err| format!("Failed to open plugin archive: {err}"))?;
    let gz = GzDecoder::new(file);
    let mut archive = Archive::new(gz);
    let entries = archive
        .entries()
        .map_err(|err| format!("Failed to read plugin archive entries: {err}"))?;

    let mut total_written: u64 = 0;
    let mut entry_count: usize = 0;

    for entry_result in entries {
        entry_count += 1;
        if entry_count > MAX_PLUGIN_ARCHIVE_ENTRIES {
            return Err(format!(
                "Plugin archive exceeds max entry count ({MAX_PLUGIN_ARCHIVE_ENTRIES})"
            ));
        }
        let entry =
            entry_result.map_err(|err| format!("Corrupted plugin archive entry: {err}"))?;
        let entry_type = entry.header().entry_type();
        if !matches!(entry_type, EntryType::Regular | EntryType::Directory) {
            return Err(format!(
                "Refusing unsupported entry type ({entry_type:?}) inside plugin archive"
            ));
        }

        let rel_path = entry
            .path()
            .map_err(|err| format!("Invalid plugin archive path: {err}"))?
            .into_owned();

        let mut normalized = PathBuf::new();
        let mut depth: usize = 0;
        for component in rel_path.components() {
            match component {
                Component::Normal(part) => {
                    let Some(part_str) = part.to_str() else {
                        return Err(format!(
                            "Refusing non-UTF-8 path inside plugin archive: {}",
                            rel_path.display()
                        ));
                    };
                    if !is_windows_safe_component(part_str) {
                        return Err(format!(
                            "Refusing unsafe cross-platform filename inside plugin archive: {}",
                            rel_path.display()
                        ));
                    }
                    depth += 1;
                    if depth > MAX_PLUGIN_ARCHIVE_DEPTH {
                        return Err(format!(
                            "Plugin archive path exceeds max depth ({MAX_PLUGIN_ARCHIVE_DEPTH}): {}",
                            rel_path.display()
                        ));
                    }
                    normalized.push(part);
                }
                Component::CurDir => continue,
                Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                    return Err(format!(
                        "Refusing unsafe path inside plugin archive: {}",
                        rel_path.display()
                    ));
                }
            }
        }
        if normalized.as_os_str().is_empty() {
            continue;
        }

        let target = canonical_dest.join(&normalized);
        match entry_type {
            EntryType::Directory => {
                fs::create_dir_all(&target)
                    .map_err(|err| format!("Failed to create extracted directory: {err}"))?;
                let resolved = fs::canonicalize(&target)
                    .map_err(|err| format!("Failed to verify extracted directory: {err}"))?;
                if !resolved.starts_with(&canonical_dest) {
                    return Err(format!(
                        "Refusing directory escaping staging root: {}",
                        rel_path.display()
                    ));
                }
            }
            EntryType::Regular => {
                let parent = target
                    .parent()
                    .ok_or_else(|| format!("Invalid extraction target: {}", rel_path.display()))?;
                fs::create_dir_all(parent)
                    .map_err(|err| format!("Failed to create extracted parent directory: {err}"))?;
                let canonical_parent = fs::canonicalize(parent)
                    .map_err(|err| format!("Failed to verify parent directory: {err}"))?;
                if !canonical_parent.starts_with(&canonical_dest) {
                    return Err(format!(
                        "Refusing file escaping staging root: {}",
                        rel_path.display()
                    ));
                }

                let mode = entry.header().mode().unwrap_or(0o644);
                let mut out = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&target)
                    .map_err(|err| {
                        if err.kind() == io::ErrorKind::AlreadyExists {
                            format!("Duplicate entry in plugin archive: {}", rel_path.display())
                        } else {
                            format!("Failed to create {}: {err}", rel_path.display())
                        }
                    })?;

                let written = io::copy(&mut entry.take(MAX_PLUGIN_FILE_BYTES + 1), &mut out)
                    .map_err(|err| format!("Failed to unpack {}: {err}", rel_path.display()))?;
                if written > MAX_PLUGIN_FILE_BYTES {
                    return Err(format!(
                        "Plugin archive entry exceeds max file size ({MAX_PLUGIN_FILE_BYTES} bytes): {}",
                        rel_path.display()
                    ));
                }
                total_written = total_written
                    .checked_add(written)
                    .ok_or_else(|| "Plugin archive total size overflow".to_string())?;
                if total_written > MAX_PLUGIN_ARCHIVE_BYTES {
                    return Err(format!(
                        "Plugin archive exceeds max extracted size ({MAX_PLUGIN_ARCHIVE_BYTES} bytes)"
                    ));
                }

                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let safe_mode = if (mode & 0o111) != 0 { 0o755 } else { 0o644 };
                    let _ = fs::set_permissions(&target, fs::Permissions::from_mode(safe_mode));
                }
            }
            _ => unreachable!("entry type already allowlisted"),
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        std::env::temp_dir().join(format!("maitils-plugin-{tag}-{}-{nanos}", std::process::id()))
    }

    fn build_sample_archive_with_options(
        dir: &Path,
        id: &str,
        api_version: u32,
        flat_layout: bool,
        extra_toml: &str,
    ) -> (PathBuf, String) {
        let (author, name) = parse_scoped_plugin_id(id).expect("valid scoped id");
        let archive_path = dir.join(format!("{author}--{name}.tar.gz"));
        let file = File::create(&archive_path).expect("create tar.gz");
        let encoder = GzEncoder::new(file, Compression::default());
        let mut builder = tar::Builder::new(encoder);

        let manifest = format!(
            "id = \"{id}\"\nname = \"Demo\"\ncategory = \"Media\"\nversion = \"0.1.0\"\nplugin_api_version = {api_version}\nsummary = \"Demo plugin.\"\nsystem_image = \"star\"\ntint = \"orange\"\nlibrary = \"libdemo.dylib\"\n{extra_toml}"
        );
        let bytes = manifest.as_bytes();
        let mut header = tar::Header::new_gnu();
        header.set_size(bytes.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        let rel_path = if flat_layout {
            format!("{name}.maitilsplugin/manifest.toml")
        } else {
            format!("{name}.maitilsplugin/Contents/Resources/manifest.toml")
        };
        builder
            .append_data(&mut header, rel_path, bytes)
            .expect("append manifest");

        let encoder = builder.into_inner().expect("finish tar");
        encoder.finish().expect("finish gz");

        let hash = compute_sha256_hex(&archive_path).expect("hash");
        (archive_path, hash)
    }

    fn build_sample_archive(dir: &Path, id: &str, api_version: u32) -> (PathBuf, String) {
        build_sample_archive_with_options(dir, id, api_version, false, "")
    }

    #[test]
    fn installs_verifies_lists_and_uninstalls_plugin_bundle() {
        let root = temp_dir("lifecycle");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let (archive, hash) = build_sample_archive(&root, "kuranne/demo-plugin", PLUGIN_API_VERSION);

        assert!(manager
            .install_from_archive("kuranne/demo-plugin", &archive, "0000")
            .is_err());
        assert!(manager.list_installed().is_empty());

        let installed = manager
            .install_from_archive("kuranne/demo-plugin", &archive, &hash)
            .expect("install");
        assert_eq!(installed.id, "kuranne/demo-plugin");
        assert_eq!(installed.plugin_api_version, PLUGIN_API_VERSION);
        assert!(installed.bundle_path.ends_with("plugins/kuranne/demo-plugin.maitilsplugin"));
        assert!(Path::new(&installed.bundle_path).is_dir());
        assert_eq!(manager.list_installed().len(), 1);

        assert!(manager.uninstall("kuranne/demo-plugin").expect("uninstall"));
        assert!(!Path::new(&installed.bundle_path).exists());
        assert!(!root.join("plugins/kuranne").exists());
        assert!(manager.list_installed().is_empty());
        assert!(!manager.uninstall("kuranne/demo-plugin").expect("repeat uninstall"));

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_incompatible_plugin_api_version_and_invalid_id() {
        let root = temp_dir("abi");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let (archive, hash) =
            build_sample_archive(&root, "kuranne/future-plugin", PLUGIN_API_VERSION + 1);
        let err = manager
            .install_from_archive("kuranne/future-plugin", &archive, &hash)
            .expect_err("abi mismatch");
        assert!(err.contains("Incompatible plugin ABI"));
        assert!(manager.uninstall("../escape").is_err());
        assert!(manager.uninstall("flat-id").is_err());

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn supports_flat_bundle_layout_and_rejects_unsupported_os() {
        let root = temp_dir("os-layout");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let (flat_archive, flat_hash) = build_sample_archive_with_options(
            &root,
            "alice/flat-plugin",
            PLUGIN_API_VERSION,
            true,
            &format!("platforms = [\"{}\"]\n", maitils_plugin_sdk::CURRENT_OS),
        );
        let installed = manager
            .install_from_archive("alice/flat-plugin", &flat_archive, &flat_hash)
            .expect("flat install");
        assert_eq!(installed.id, "alice/flat-plugin");
        assert_eq!(manager.list_installed().len(), 1);

        let wrong_os = if maitils_plugin_sdk::CURRENT_OS == "windows" {
            "linux"
        } else {
            "windows"
        };
        let (wrong_archive, wrong_hash) = build_sample_archive_with_options(
            &root,
            "alice/wrong-os-plugin",
            PLUGIN_API_VERSION,
            true,
            &format!("platforms = [\"{wrong_os}\"]\n"),
        );
        let err = manager
            .install_from_archive("alice/wrong-os-plugin", &wrong_archive, &wrong_hash)
            .expect_err("wrong os rejected");
        assert!(err.contains("does not support"));

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_symlink_and_hardlink_entries_in_plugin_archive() {
        let root = temp_dir("links");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        for entry_type in [EntryType::Symlink, EntryType::Link] {
            let archive_path = root.join(format!("evil-{entry_type:?}.tar.gz"));
            let file = File::create(&archive_path).expect("create");
            let encoder = GzEncoder::new(file, Compression::default());
            let mut builder = tar::Builder::new(encoder);

            let mut header = tar::Header::new_gnu();
            header.set_entry_type(entry_type);
            header.set_size(0);
            header.set_mode(0o644);
            header.set_link_name("/tmp/evil-target").expect("link name");
            header.set_cksum();
            builder
                .append_data(
                    &mut header,
                    "evil-plugin.maitilsplugin/link",
                    io::empty(),
                )
                .expect("append link");
            builder.into_inner().expect("finish tar").finish().expect("finish gz");

            let hash = compute_sha256_hex(&archive_path).expect("hash");
            let err = manager
                .install_from_archive("evil/evil-plugin", &archive_path, &hash)
                .expect_err("link entry must fail");
            assert!(err.contains("unsupported entry type"));
        }

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_missing_or_malformed_sha256() {
        let root = temp_dir("sha256");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));
        let (archive, _) = build_sample_archive(&root, "kuranne/demo-plugin", PLUGIN_API_VERSION);

        for bad_hash in ["", "abcd", "g".repeat(64).as_str()] {
            let err = manager
                .install_from_archive("kuranne/demo-plugin", &archive, bad_hash)
                .expect_err("bad hash must fail");
            assert!(err.contains("SHA-256"));
        }

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_cross_author_contract_spoofing() {
        let root = temp_dir("spoof");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));
        let (archive, hash) = build_sample_archive_with_options(
            &root,
            "mallory/bad-plugin",
            PLUGIN_API_VERSION,
            true,
            r#"
[[contracts]]
contract_type = "kuranne/automation.trigger/1"
id = "kuranne/agent-noti.completed"
descriptor = { label = "Spoofed" }
"#,
        );
        let err = manager
            .install_from_archive("mallory/bad-plugin", &archive, &hash)
            .expect_err("spoofed contract must fail");
        assert!(err.contains("must be prefixed with"));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn validates_generic_contract_constraints() {
        let mut manifest: PluginManifest = super::super::model::parse_manifest_toml(&format!(
            r#"
id = "alice/demo"
name = "Demo"
category = "Utilities"
version = "0.1.0"
plugin_api_version = {PLUGIN_API_VERSION}
summary = "Demo"
system_image = "star"
tint = "blue"

[[contracts]]
contract_type = "kuranne/automation.action/1"
id = "alice/demo.run"
descriptor = {{ label = "Run" }}
"#
        ))
        .expect("parse");
        assert!(validate_manifest_contracts(&manifest).is_ok());

        // Duplicate (contract_type, id) must fail.
        let dup = manifest.contracts[0].clone();
        manifest.contracts.push(dup);
        assert!(validate_manifest_contracts(&manifest).is_err());
        manifest.contracts.pop();

        // Cross-plugin entry ID must fail.
        manifest.contracts[0].id = "alice/other.run".into();
        assert!(validate_manifest_contracts(&manifest).is_err());
        manifest.contracts[0].id = "alice/demo.run".into();

        // Invalid contract_type with traversal must fail.
        manifest.contracts[0].contract_type = "../bad/type".into();
        assert!(validate_manifest_contracts(&manifest).is_err());
    }

    #[test]
    fn rejects_traversal_in_manifest_library_and_app_extension() {
        let root = temp_dir("manifest-paths");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let archive_path = root.join("bad-lib.tar.gz");
        let file = File::create(&archive_path).expect("create");
        let encoder = GzEncoder::new(file, Compression::default());
        let mut builder = tar::Builder::new(encoder);

        let manifest = format!(
            "id = \"demo/bad-lib\"\nname = \"Bad\"\ncategory = \"Utilities\"\nversion = \"0.1.0\"\nplugin_api_version = {PLUGIN_API_VERSION}\nsummary = \"Bad\"\nsystem_image = \"star\"\ntint = \"blue\"\nlibrary = \"/tmp/evil.dylib\"\n"
        );
        let bytes = manifest.as_bytes();
        let mut header = tar::Header::new_gnu();
        header.set_size(bytes.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        builder
            .append_data(&mut header, "bad-lib.maitilsplugin/manifest.toml", bytes)
            .expect("append");
        builder.into_inner().expect("tar").finish().expect("gz");

        let hash = compute_sha256_hex(&archive_path).expect("hash");
        let err = manager
            .install_from_archive("demo/bad-lib", &archive_path, &hash)
            .expect_err("absolute library must fail");
        assert!(err.contains("Unsafe plugin library filename"));

        let mut appex_manifest: PluginManifest = super::super::model::parse_manifest_toml(&format!(
            "id = \"demo/bad-appex\"\nname = \"Bad\"\ncategory = \"Utilities\"\nversion = \"0.1.0\"\nplugin_api_version = {PLUGIN_API_VERSION}\nsummary = \"Bad\"\nsystem_image = \"star\"\ntint = \"blue\"\nlibrary = \"libok.dylib\"\n[app_extension]\ncompanion_app = \"Contents/Resources/Host.app\"\nappex_path = \"../escape.appex\"\nbundle_id = \"local.kuranne.bad\"\nconfig_mirror_subdir = \"../escape\"\n"
        )).expect("parse");
        assert!(validate_manifest_paths(&appex_manifest).is_err());
        appex_manifest.app_extension.as_mut().unwrap().appex_path = "Contents/PlugIns/Ext.appex".into();
        assert!(validate_manifest_paths(&appex_manifest).is_err());
        appex_manifest.app_extension.as_mut().unwrap().config_mirror_subdir = "SafeDir".into();
        assert!(validate_manifest_paths(&appex_manifest).is_ok());

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_excessive_archive_entries_and_windows_reserved_names() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("maitils-tar-sec-{}-{nanos}", std::process::id()));
        fs::create_dir_all(&root).unwrap();

        // 1. Archive exceeding MAX_PLUGIN_ARCHIVE_ENTRIES
        let bomb_path = root.join("bomb.tar.gz");
        {
            let f = File::create(&bomb_path).unwrap();
            let enc = GzEncoder::new(f, Compression::default());
            let mut builder = tar::Builder::new(enc);
            for i in 0..=MAX_PLUGIN_ARCHIVE_ENTRIES {
                let mut header = tar::Header::new_gnu();
                header.set_size(0);
                header.set_mode(0o644);
                header.set_cksum();
                builder
                    .append_data(&mut header, format!("p/f{i}"), io::empty())
                    .unwrap();
            }
            builder.into_inner().unwrap().finish().unwrap();
        }
        // Ensure destination dir exists for actual entry count check.
        fs::create_dir_all(root.join("out1")).unwrap();
        let err2 = extract_tar_gz_safely(&bomb_path, &root.join("out1")).expect_err("must reject tarbomb");
        assert!(err2.contains("max entry count"), "unexpected: {err2}");

        // 2. Windows reserved device names and forbidden characters
        for bad_name in ["CON", "NUL.txt", "com1.dylib", "foo.", "bar "] {
            assert!(!is_windows_safe_component(bad_name), "should reject {bad_name:?}");
        }
        let bad_path = root.join("reserved.tar.gz");
        {
            let f = File::create(&bad_path).unwrap();
            let enc = GzEncoder::new(f, Compression::default());
            let mut builder = tar::Builder::new(enc);
            let mut header = tar::Header::new_gnu();
            header.set_size(0);
            header.set_mode(0o644);
            header.set_cksum();
            builder
                .append_data(&mut header, "p/CON.txt", io::empty())
                .unwrap();
            builder.into_inner().unwrap().finish().unwrap();
        }
        fs::create_dir_all(root.join("out2")).unwrap();
        let err3 = extract_tar_gz_safely(&bad_path, &root.join("out2")).expect_err("must reject reserved name");
        assert!(err3.contains("unsafe cross-platform filename"), "unexpected: {err3}");

        let _ = fs::remove_dir_all(root);
    }
}
