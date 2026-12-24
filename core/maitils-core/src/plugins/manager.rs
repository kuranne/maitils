//! Verified installation, ABI validation, listing, and removal of `.maitilsplugin` bundles.

use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};
use tar::Archive;

use super::model::{parse_manifest_toml, InstalledPluginInfo, PLUGIN_API_VERSION};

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

    /// Scans `plugins_dir` for valid `.maitilsplugin` bundles containing a `manifest.toml`.
    pub fn list_installed(&self) -> Vec<InstalledPluginInfo> {
        let Ok(entries) = fs::read_dir(&self.plugins_dir) else {
            return Vec::new();
        };

        let mut plugins = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("maitilsplugin") {
                continue;
            }
            let Some(manifest_path) = resolve_manifest_path(&path) else {
                continue;
            };
            let Ok(raw) = fs::read_to_string(&manifest_path) else {
                continue;
            };
            let Ok(manifest) = parse_manifest_toml(&raw) else {
                continue;
            };
            if validate_plugin_id(&manifest.id).is_err() {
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
        plugins.sort_by(|a, b| a.id.cmp(&b.id));
        plugins
    }

    /// Verifies SHA-256, safely extracts a `.tar.gz` archive, checks `plugin_api_version`,
    /// and atomically installs `<plugin_id>.maitilsplugin` into `plugins_dir`.
    pub fn install_from_archive(
        &self,
        plugin_id: &str,
        archive_path: &Path,
        expected_sha256: &str,
    ) -> Result<InstalledPluginInfo, String> {
        validate_plugin_id(plugin_id)?;
        let expected_hash = expected_sha256.trim().to_ascii_lowercase();
        if !expected_hash.is_empty() {
            let actual_hash = compute_sha256_hex(archive_path)?;
            if actual_hash != expected_hash {
                return Err(format!(
                    "SHA-256 mismatch for {plugin_id}: expected {expected_hash}, got {actual_hash}"
                ));
            }
        }

        fs::create_dir_all(&self.plugins_dir)
            .map_err(|err| format!("Failed to create plugins directory: {err}"))?;

        let staging_dir = self
            .plugins_dir
            .join(format!(".staging-{plugin_id}-{}", std::process::id()));
        if staging_dir.exists() {
            let _ = fs::remove_dir_all(&staging_dir);
        }
        fs::create_dir_all(&staging_dir)
            .map_err(|err| format!("Failed to create plugin staging directory: {err}"))?;

        let install_result = (|| -> Result<InstalledPluginInfo, String> {
            extract_tar_gz_safely(archive_path, &staging_dir)?;

            let bundle_name = format!("{plugin_id}.maitilsplugin");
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

            let target_bundle = self.plugins_dir.join(&bundle_name);
            let backup_bundle = self
                .plugins_dir
                .join(format!(".backup-{plugin_id}-{}", std::process::id()));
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

    /// Removes `<plugin_id>.maitilsplugin` from disk without deleting user TOML config files.
    pub fn uninstall(&self, plugin_id: &str) -> Result<bool, String> {
        validate_plugin_id(plugin_id)?;
        let target_bundle = self.plugins_dir.join(format!("{plugin_id}.maitilsplugin"));
        if !target_bundle.exists() {
            return Ok(false);
        }
        fs::remove_dir_all(&target_bundle)
            .map_err(|err| format!("Failed to remove plugin {plugin_id}: {err}"))?;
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

/// Restricts plugin identifiers to safe lowercase slugs (`[a-z0-9-]+`).
fn validate_plugin_id(plugin_id: &str) -> Result<(), String> {
    if plugin_id.is_empty()
        || !plugin_id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err(format!("Invalid plugin identifier: {plugin_id:?}"));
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

/// Extracts a `.tar.gz` archive into `dest`, rejecting path traversal and absolute entries.
fn extract_tar_gz_safely(archive_path: &Path, dest: &Path) -> Result<(), String> {
    let file = File::open(archive_path)
        .map_err(|err| format!("Failed to open plugin archive: {err}"))?;
    let gz = GzDecoder::new(file);
    let mut archive = Archive::new(gz);
    let entries = archive
        .entries()
        .map_err(|err| format!("Failed to read plugin archive entries: {err}"))?;

    for entry_result in entries {
        let mut entry =
            entry_result.map_err(|err| format!("Corrupted plugin archive entry: {err}"))?;
        let rel_path = entry
            .path()
            .map_err(|err| format!("Invalid plugin archive path: {err}"))?
            .into_owned();

        if rel_path.components().any(|component| {
            matches!(
                component,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        }) {
            return Err(format!(
                "Refusing unsafe path inside plugin archive: {}",
                rel_path.display()
            ));
        }

        let target = dest.join(&rel_path);
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)
                .map_err(|err| format!("Failed to create extracted parent directory: {err}"))?;
        }
        entry.unpack(&target).map_err(|err| {
            if err.kind() == io::ErrorKind::AlreadyExists {
                format!("Duplicate entry in plugin archive: {}", rel_path.display())
            } else {
                format!("Failed to unpack {}: {err}", rel_path.display())
            }
        })?;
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
        platforms_toml: &str,
    ) -> (PathBuf, String) {
        let archive_path = dir.join(format!("{id}.tar.gz"));
        let file = File::create(&archive_path).expect("create tar.gz");
        let encoder = GzEncoder::new(file, Compression::default());
        let mut builder = tar::Builder::new(encoder);

        let manifest = format!(
            "id = \"{id}\"\nname = \"Demo\"\ncategory = \"Media\"\nversion = \"0.1.0\"\nplugin_api_version = {api_version}\nsummary = \"Demo plugin.\"\nsystem_image = \"star\"\ntint = \"orange\"\nlibrary = \"libdemo.dylib\"\n{platforms_toml}"
        );
        let bytes = manifest.as_bytes();
        let mut header = tar::Header::new_gnu();
        header.set_size(bytes.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        let rel_path = if flat_layout {
            format!("{id}.maitilsplugin/manifest.toml")
        } else {
            format!("{id}.maitilsplugin/Contents/Resources/manifest.toml")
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

        let (archive, hash) = build_sample_archive(&root, "demo-plugin", PLUGIN_API_VERSION);

        // Wrong hash must fail cleanly without creating a bundle.
        assert!(manager
            .install_from_archive("demo-plugin", &archive, "0000")
            .is_err());
        assert!(manager.list_installed().is_empty());

        // Matching hash installs and surfaces in list_installed().
        let installed = manager
            .install_from_archive("demo-plugin", &archive, &hash)
            .expect("install");
        assert_eq!(installed.id, "demo-plugin");
        assert_eq!(installed.plugin_api_version, PLUGIN_API_VERSION);
        assert!(Path::new(&installed.bundle_path).is_dir());
        assert_eq!(manager.list_installed().len(), 1);

        // Uninstall deletes the bundle directory completely.
        assert!(manager.uninstall("demo-plugin").expect("uninstall"));
        assert!(!Path::new(&installed.bundle_path).exists());
        assert!(manager.list_installed().is_empty());
        assert!(!manager.uninstall("demo-plugin").expect("repeat uninstall"));

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn rejects_incompatible_plugin_api_version_and_invalid_id() {
        let root = temp_dir("abi");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let (archive, hash) = build_sample_archive(&root, "future-plugin", PLUGIN_API_VERSION + 1);
        let err = manager
            .install_from_archive("future-plugin", &archive, &hash)
            .expect_err("abi mismatch");
        assert!(err.contains("Incompatible plugin ABI"));
        assert!(manager.uninstall("../escape").is_err());

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn supports_flat_bundle_layout_and_rejects_unsupported_os() {
        let root = temp_dir("os-layout");
        fs::create_dir_all(&root).expect("mkdir");
        let manager = PluginManager::new(root.join("plugins"));

        let (flat_archive, flat_hash) = build_sample_archive_with_options(
            &root,
            "flat-plugin",
            PLUGIN_API_VERSION,
            true,
            &format!("platforms = [\"{}\"]\n", maitils_plugin_sdk::CURRENT_OS),
        );
        let installed = manager
            .install_from_archive("flat-plugin", &flat_archive, &flat_hash)
            .expect("flat install");
        assert_eq!(installed.id, "flat-plugin");
        assert_eq!(manager.list_installed().len(), 1);

        let wrong_os = if maitils_plugin_sdk::CURRENT_OS == "windows" {
            "linux"
        } else {
            "windows"
        };
        let (wrong_archive, wrong_hash) = build_sample_archive_with_options(
            &root,
            "wrong-os-plugin",
            PLUGIN_API_VERSION,
            true,
            &format!("platforms = [\"{wrong_os}\"]\n"),
        );
        let err = manager
            .install_from_archive("wrong-os-plugin", &wrong_archive, &wrong_hash)
            .expect_err("wrong os rejected");
        assert!(err.contains("does not support"));

        let _ = fs::remove_dir_all(root);
    }
}
