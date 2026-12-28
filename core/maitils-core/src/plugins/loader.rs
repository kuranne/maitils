//! Dynamic loader for pure-Rust `cdylib` Maitils plugins backed by `libloading`.

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};

use libloading::Library;

use super::model::{PluginManifest, PLUGIN_API_VERSION};

type AbiVersionFn = unsafe extern "C" fn() -> u32;
type ManifestJsonFn = unsafe extern "C" fn() -> *mut c_char;
type RenderUiFn = unsafe extern "C" fn(*const c_char) -> *mut c_char;
type HandleEventFn = unsafe extern "C" fn(*const c_char, *const c_char) -> *mut c_char;
type FreeStringFn = unsafe extern "C" fn(*mut c_char);

struct LoadedNativePlugin {
    library: Library,
    manifest_json: String,
}

impl LoadedNativePlugin {
    /// Calls `maitils_plugin_manifest_json`, copies the JSON string, and frees it via the plugin's allocator.
    fn invoke_manifest_json(library: &Library) -> Result<String, String> {
        unsafe {
            let manifest_fn = library
                .get::<ManifestJsonFn>(b"maitils_plugin_manifest_json\0")
                .map_err(|err| format!("Missing maitils_plugin_manifest_json: {err}"))?;
            let free_fn = library
                .get::<FreeStringFn>(b"maitils_plugin_free_string\0")
                .map_err(|err| format!("Missing maitils_plugin_free_string: {err}"))?;
            let raw = manifest_fn();
            if raw.is_null() {
                return Err("Plugin returned null manifest JSON".into());
            }
            let text = CStr::from_ptr(raw).to_string_lossy().into_owned();
            free_fn(raw);
            Ok(text)
        }
    }

    fn invoke_render_ui(&self, context_json: &str) -> Result<String, String> {
        let c_ctx = CString::new(context_json.replace('\0', ""))
            .map_err(|err| format!("Invalid context JSON: {err}"))?;
        unsafe {
            let render_fn = self
                .library
                .get::<RenderUiFn>(b"maitils_plugin_render_ui_json\0")
                .map_err(|err| format!("Missing maitils_plugin_render_ui_json: {err}"))?;
            let free_fn = self
                .library
                .get::<FreeStringFn>(b"maitils_plugin_free_string\0")
                .map_err(|err| format!("Missing maitils_plugin_free_string: {err}"))?;
            let raw = render_fn(c_ctx.as_ptr());
            if raw.is_null() {
                return Err("Plugin returned null UI JSON".into());
            }
            let text = CStr::from_ptr(raw).to_string_lossy().into_owned();
            free_fn(raw);
            Ok(text)
        }
    }

    fn invoke_handle_event(&self, context_json: &str, event_json: &str) -> Result<String, String> {
        let c_ctx = CString::new(context_json.replace('\0', ""))
            .map_err(|err| format!("Invalid context JSON: {err}"))?;
        let c_ev = CString::new(event_json.replace('\0', ""))
            .map_err(|err| format!("Invalid event JSON: {err}"))?;
        unsafe {
            let handle_fn = self
                .library
                .get::<HandleEventFn>(b"maitils_plugin_handle_event_json\0")
                .map_err(|err| format!("Missing maitils_plugin_handle_event_json: {err}"))?;
            let free_fn = self
                .library
                .get::<FreeStringFn>(b"maitils_plugin_free_string\0")
                .map_err(|err| format!("Missing maitils_plugin_free_string: {err}"))?;
            let raw = handle_fn(c_ctx.as_ptr(), c_ev.as_ptr());
            if raw.is_null() {
                return Err("Plugin returned null event response JSON".into());
            }
            let text = CStr::from_ptr(raw).to_string_lossy().into_owned();
            free_fn(raw);
            Ok(text)
        }
    }
}

/// Owns live `libloading::Library` handles for all loaded pure-Rust plugins.
#[derive(Default)]
pub struct NativePluginLoader {
    loaded: HashMap<String, LoadedNativePlugin>,
}

impl NativePluginLoader {
    /// Creates an empty loader with no active dynamic libraries.
    pub fn new() -> Self {
        Self {
            loaded: HashMap::new(),
        }
    }

    /// Returns whether `plugin_id` currently has a loaded dynamic library.
    pub fn is_loaded(&self, plugin_id: &str) -> bool {
        self.loaded.contains_key(plugin_id)
    }

    /// Returns the live manifest JSON extracted from `plugin_id`'s dylib on load.
    pub fn manifest_json(&self, plugin_id: &str) -> Option<&str> {
        self.loaded
            .get(plugin_id)
            .map(|p| p.manifest_json.as_str())
    }

    /// Resolves and loads the plugin's pure-Rust `cdylib`, verifying ABI v3 & live manifest ownership,
    /// and returns the live manifest JSON exported directly by the dynamic library.
    pub fn load(&mut self, bundle_dir: &Path, manifest: &PluginManifest) -> Result<String, String> {
        if let Some(existing) = self.loaded.get(&manifest.id) {
            return Ok(existing.manifest_json.clone());
        }
        if manifest.library.trim().is_empty() {
            return Err(format!("Plugin {} manifest is missing library field", manifest.id));
        }

        let lib_path = resolve_library_path(bundle_dir, &manifest.library).ok_or_else(|| {
            format!(
                "Native library {} not found inside {}",
                manifest.library,
                bundle_dir.display()
            )
        })?;

        let library = unsafe { Library::new(&lib_path) }.map_err(|err| {
            format!("Failed to load plugin library {}: {err}", lib_path.display())
        })?;

        let abi_version = unsafe {
            let abi_fn = library
                .get::<AbiVersionFn>(b"maitils_plugin_abi_version\0")
                .map_err(|err| format!("Missing maitils_plugin_abi_version: {err}"))?;
            abi_fn()
        };

        if abi_version != PLUGIN_API_VERSION {
            return Err(format!(
                "Incompatible native plugin ABI for {}: got v{abi_version}, host supports v{PLUGIN_API_VERSION}",
                manifest.id
            ));
        }

        let live_json = LoadedNativePlugin::invoke_manifest_json(&library)?;
        let live_manifest: PluginManifest = serde_json::from_str(&live_json)
            .map_err(|err| format!("Invalid manifest JSON exported by {}: {err}", manifest.id))?;
        if live_manifest.id != manifest.id {
            return Err(format!(
                "Manifest ID mismatch in {}: bundle expects {}, dylib exports {}",
                manifest.id, manifest.id, live_manifest.id
            ));
        }
        if live_manifest.plugin_api_version != PLUGIN_API_VERSION {
            return Err(format!(
                "Incompatible live manifest ABI in {}: got v{}, host supports v{PLUGIN_API_VERSION}",
                manifest.id, live_manifest.plugin_api_version
            ));
        }
        super::manager::validate_manifest_paths(&live_manifest)?;
        super::manager::validate_manifest_contributions(&live_manifest)?;

        self.loaded.insert(
            manifest.id.clone(),
            LoadedNativePlugin {
                library,
                manifest_json: live_json.clone(),
            },
        );
        Ok(live_json)
    }

    /// Unloads `plugin_id` by dropping its `Library` handle.
    pub fn unload(&mut self, plugin_id: &str) -> bool {
        self.loaded.remove(plugin_id).is_some()
    }

    /// Calls `maitils_plugin_render_ui_json` on a loaded plugin.
    pub fn render_ui_json(&self, plugin_id: &str, context_json: &str) -> Result<String, String> {
        let plugin = self
            .loaded
            .get(plugin_id)
            .ok_or_else(|| format!("Plugin {plugin_id} is not loaded"))?;
        plugin.invoke_render_ui(context_json)
    }

    /// Calls `maitils_plugin_handle_event_json` on a loaded plugin.
    pub fn handle_event_json(
        &self,
        plugin_id: &str,
        context_json: &str,
        event_json: &str,
    ) -> Result<String, String> {
        let plugin = self
            .loaded
            .get(plugin_id)
            .ok_or_else(|| format!("Plugin {plugin_id} is not loaded"))?;
        plugin.invoke_handle_event(context_json, event_json)
    }
}

fn resolve_library_path(bundle_dir: &Path, library_name: &str) -> Option<PathBuf> {
    if !super::manager::is_safe_single_filename(library_name) {
        return None;
    }
    let canonical_bundle = std::fs::canonicalize(bundle_dir).ok()?;
    for candidate in [
        bundle_dir.join("Contents/MacOS").join(library_name),
        bundle_dir.join(library_name),
    ] {
        if candidate.is_file() {
            let canonical_candidate = std::fs::canonicalize(&candidate).ok()?;
            if canonical_candidate.starts_with(&canonical_bundle) {
                return Some(canonical_candidate);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn resolve_library_path_rejects_traversal_and_absolute_paths() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-loader-{}-{nanos}", std::process::id()));
        let bundle = dir.join("demo.maitilsplugin");
        fs::create_dir_all(&bundle).unwrap();
        let valid = bundle.join("libdemo.dylib");
        fs::write(&valid, b"ok").unwrap();

        assert!(resolve_library_path(&bundle, "libdemo.dylib").is_some());
        assert!(resolve_library_path(&bundle, "/etc/passwd").is_none());
        assert!(resolve_library_path(&bundle, "../libdemo.dylib").is_none());
        assert!(resolve_library_path(&bundle, "sub/libdemo.dylib").is_none());
        assert!(resolve_library_path(&bundle, "-flag.dylib").is_none());

        let _ = fs::remove_dir_all(dir);
    }
}
