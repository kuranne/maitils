//! Dynamic ABI v5 loader for stateful pure-Rust `cdylib` Maitils plugins backed by `libloading`.
//!
//! Strict lifecycle ordering prevents use-after-unload crashes:
//! - On load: resolve `maitils_plugin_entry` -> verify `abi_major == 5` -> query factory ->
//!   validate live manifest & contracts -> bind `MaitilsHost` -> register static contracts ->
//!   `create_plugin` -> `init` -> `start`.
//! - On unload: `stop` -> `bus.unregister_owner(id)` -> `destroy` -> drop `BoundHostContext` ->
//!   drop `Library`.

use std::collections::HashMap;
use std::ffi::CString;
use std::mem::size_of;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::{Arc, RwLock};

use libloading::Library;
use maitils_abi::{
    MaitilsByteSlice, MaitilsHost, MaitilsPlugin, MaitilsPluginBusInterestV1,
    MaitilsPluginDeclarativeUiV1, MaitilsPluginEntry, MaitilsPluginEntryFn, MaitilsPluginFactoryV1,
    CAP_PLUGIN_BUS_INTEREST_V1, CAP_PLUGIN_FACTORY_V1, CAP_PLUGIN_UI_DECLARATIVE_V1,
};

use super::model::{PluginManifest, PLUGIN_API_VERSION};
use crate::bus::{
    BoundConfigHooks, BoundHostContext, BusParticipant, NeutralPluginBus, UiCapsCheck,
    UNREGISTER_DRAIN_TIMEOUT,
};

struct PluginPointers {
    plugin_ptr: *mut MaitilsPlugin,
    ui_vtable: *const MaitilsPluginDeclarativeUiV1,
    host_box: Option<Box<BoundHostContext>>,
    raw_host: Option<Box<MaitilsHost>>,
    library: Option<Library>,
}

/// Live handle owning an ABI v5 dynamic library and its stateful plugin instance.
///
/// Lock ordering: ALWAYS call `self.bus.unregister_owner_timeout(&self.plugin_id, ...)` BEFORE
/// acquiring `self.pointers.write()`, and never hold `self.pointers` across `unregister_owner`.
pub struct LoadedNativePlugin {
    plugin_id: String,
    bus: Arc<NeutralPluginBus>,
    pointers: RwLock<PluginPointers>,
    manifest_json: String,
}

unsafe impl Send for LoadedNativePlugin {}
unsafe impl Sync for LoadedNativePlugin {}

impl LoadedNativePlugin {
    /// Returns the live manifest JSON extracted from the plugin dylib on load.
    pub fn manifest_json(&self) -> &str {
        &self.manifest_json
    }

    /// Invokes `render_ui` while holding only a shared `pointers` read lock.
    pub fn invoke_render_ui(&self, context_json: &str) -> Result<String, String> {
        let ptrs = self.pointers.read().unwrap_or_else(|e| e.into_inner());
        if ptrs.plugin_ptr.is_null() {
            return Err(format!("Plugin {} has been unloaded", self.plugin_id));
        }
        if ptrs.ui_vtable.is_null() {
            return Err(format!(
                "Plugin {} does not expose {CAP_PLUGIN_UI_DECLARATIVE_V1}",
                self.plugin_id
            ));
        }
        unsafe {
            let vtable = &*ptrs.ui_vtable;
            let Some(render_fn) = vtable.render_ui else {
                return Err(format!(
                    "Plugin {} declarative UI vtable is missing render_ui",
                    self.plugin_id
                ));
            };
            let buf = render_fn(
                ptrs.plugin_ptr,
                MaitilsByteSlice::from_bytes(context_json.as_bytes()),
                ptr::null(),
            );
            if buf.ptr.is_null() || buf.len == 0 {
                return Err("Plugin returned empty UI JSON".into());
            }
            Ok(buf.into_string_lossy())
        }
    }

    /// Invokes `handle_event` while holding only a shared `pointers` read lock.
    pub fn invoke_handle_event(&self, context_json: &str, event_json: &str) -> Result<String, String> {
        let ptrs = self.pointers.read().unwrap_or_else(|e| e.into_inner());
        if ptrs.plugin_ptr.is_null() {
            return Err(format!("Plugin {} has been unloaded", self.plugin_id));
        }
        if ptrs.ui_vtable.is_null() {
            return Err(format!(
                "Plugin {} does not expose {CAP_PLUGIN_UI_DECLARATIVE_V1}",
                self.plugin_id
            ));
        }
        unsafe {
            let vtable = &*ptrs.ui_vtable;
            let Some(handle_fn) = vtable.handle_event else {
                return Err(format!(
                    "Plugin {} declarative UI vtable is missing handle_event",
                    self.plugin_id
                ));
            };
            let buf = handle_fn(
                ptrs.plugin_ptr,
                MaitilsByteSlice::from_bytes(context_json.as_bytes()),
                MaitilsByteSlice::from_bytes(event_json.as_bytes()),
                ptr::null(),
            );
            if buf.ptr.is_null() || buf.len == 0 {
                return Ok("{\"effects\":[]}".into());
            }
            Ok(buf.into_string_lossy())
        }
    }

    /// Drains all in-flight bus callbacks, stops, unregisters any leftovers, and destroys the plugin.
    /// If draining times out, intentionally skips `destroy`/`dlclose` and leaks the library and host
    /// context so any still-running callback cannot jump into unmapped code or freed memory.
    pub fn teardown(&self) {
        // 1. Drain all in-flight bus/RPC/interest callbacks FIRST (before taking write lock).
        let drained_before_stop = self
            .bus
            .unregister_owner_timeout(&self.plugin_id, UNREGISTER_DRAIN_TIMEOUT);

        // 2. Wait for any in-flight render_ui / handle_event calls to finish.
        let mut ptrs = self.pointers.write().unwrap_or_else(|e| e.into_inner());
        if ptrs.plugin_ptr.is_null() {
            return;
        }
        if !drained_before_stop {
            eprintln!(
                "maitils loader: timed out draining callbacks for `{}` before stop; leaking dylib to prevent UAF",
                self.plugin_id
            );
            ptrs.plugin_ptr = ptr::null_mut();
            ptrs.ui_vtable = ptr::null();
            std::mem::forget(ptrs.host_box.take());
            std::mem::forget(ptrs.raw_host.take());
            std::mem::forget(ptrs.library.take());
            return;
        }

        unsafe {
            if let Some(stop_fn) = (*ptrs.plugin_ptr).stop {
                stop_fn(ptrs.plugin_ptr);
            }
        }
        // Safety pass in case `stop()` registered anything on the bus.
        let drained_after_stop = self
            .bus
            .unregister_owner_timeout(&self.plugin_id, UNREGISTER_DRAIN_TIMEOUT);
        if !drained_after_stop {
            eprintln!(
                "maitils loader: timed out draining callbacks for `{}` after stop; leaking dylib to prevent UAF",
                self.plugin_id
            );
            ptrs.plugin_ptr = ptr::null_mut();
            ptrs.ui_vtable = ptr::null();
            std::mem::forget(ptrs.host_box.take());
            std::mem::forget(ptrs.raw_host.take());
            std::mem::forget(ptrs.library.take());
            return;
        }

        unsafe {
            if let Some(destroy_fn) = (*ptrs.plugin_ptr).destroy {
                destroy_fn(ptrs.plugin_ptr);
            }
        }
        ptrs.plugin_ptr = ptr::null_mut();
        ptrs.ui_vtable = ptr::null();
    }
}

impl Drop for LoadedNativePlugin {
    fn drop(&mut self) {
        self.teardown();
    }
}

/// Owns live `libloading::Library` handles and stateful ABI v5 plugin instances.
pub struct NativePluginLoader {
    bus: Arc<NeutralPluginBus>,
    loaded: HashMap<String, Arc<LoadedNativePlugin>>,
}

impl Default for NativePluginLoader {
    fn default() -> Self {
        Self::new(NeutralPluginBus::new())
    }
}

impl NativePluginLoader {
    /// Creates an empty loader wired to `bus`.
    pub fn new(bus: Arc<NeutralPluginBus>) -> Self {
        Self {
            bus,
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

    /// Returns the cloned `Arc` handle for a loaded plugin so callers can invoke outside locks.
    pub fn get_loaded(&self, plugin_id: &str) -> Option<Arc<LoadedNativePlugin>> {
        self.loaded.get(plugin_id).map(Arc::clone)
    }

    /// Inserts `plugin` if `plugin_id` is not already loaded; returns the existing handle on race.
    pub fn insert_loaded(
        &mut self,
        plugin_id: String,
        plugin: Arc<LoadedNativePlugin>,
    ) -> Result<Arc<LoadedNativePlugin>, Arc<LoadedNativePlugin>> {
        if let Some(existing) = self.loaded.get(&plugin_id) {
            return Err(Arc::clone(existing));
        }
        self.loaded.insert(plugin_id, Arc::clone(&plugin));
        Ok(plugin)
    }

    /// Removes and returns a loaded plugin handle so teardown/dlclose runs outside loader locks.
    pub fn take_loaded(&mut self, plugin_id: &str) -> Option<Arc<LoadedNativePlugin>> {
        self.loaded.remove(plugin_id)
    }

    /// Drains and returns all loaded plugin handles for lock-free teardown.
    pub fn drain_all(&mut self) -> Vec<Arc<LoadedNativePlugin>> {
        self.loaded.drain().map(|(_, p)| p).collect()
    }

    /// Resolves and loads an ABI v5 `cdylib`, validates manifest/contracts, binds a scoped
    /// `MaitilsHost`, registers static contracts on the bus, and initializes the plugin instance.
    pub fn load(&mut self, bundle_dir: &Path, manifest: &PluginManifest) -> Result<String, String> {
        self.load_with_hooks(bundle_dir, manifest, None, None)
    }

    /// Same as [`Self::load`] but attaches optional per-plugin config and UI capability hooks.
    pub fn load_with_hooks(
        &mut self,
        bundle_dir: &Path,
        manifest: &PluginManifest,
        config_hooks: Option<BoundConfigHooks>,
        ui_caps: Option<UiCapsCheck>,
    ) -> Result<String, String> {
        if let Some(existing) = self.loaded.get(&manifest.id) {
            return Ok(existing.manifest_json.clone());
        }
        let loaded = Self::instantiate_plugin(
            Arc::clone(&self.bus),
            bundle_dir,
            manifest,
            config_hooks,
            ui_caps,
        )?;
        let json = loaded.manifest_json.clone();
        self.loaded.insert(manifest.id.clone(), loaded);
        Ok(json)
    }

    /// Loads, validates, initializes, and starts a plugin without holding any loader mutex.
    pub fn instantiate_plugin(
        bus: Arc<NeutralPluginBus>,
        bundle_dir: &Path,
        manifest: &PluginManifest,
        config_hooks: Option<BoundConfigHooks>,
        ui_caps: Option<UiCapsCheck>,
    ) -> Result<Arc<LoadedNativePlugin>, String> {
        if manifest.library.trim().is_empty() {
            return Err(format!(
                "Plugin {} manifest is missing library field",
                manifest.id
            ));
        }

        let lib_path = resolve_library_path(bundle_dir, &manifest.library).ok_or_else(|| {
            format!(
                "Native library {} not found inside {}",
                manifest.library,
                bundle_dir.display()
            )
        })?;

        let library = unsafe { Library::new(&lib_path) }.map_err(|err| {
            format!(
                "Failed to load plugin library {}: {err}",
                lib_path.display()
            )
        })?;

        let entry_ptr = unsafe {
            let entry_fn = library
                .get::<MaitilsPluginEntryFn>(b"maitils_plugin_entry\0")
                .map_err(|err| format!("Missing maitils_plugin_entry: {err}"))?;
            entry_fn()
        };
        if entry_ptr.is_null() {
            return Err(format!(
                "Plugin {} returned null MaitilsPluginEntry",
                manifest.id
            ));
        }
        let entry = unsafe { &*entry_ptr };
        if (entry.struct_size as usize) < size_of::<MaitilsPluginEntry>() {
            return Err(format!(
                "Plugin {} entry struct_size too small: {} < {}",
                manifest.id,
                entry.struct_size,
                size_of::<MaitilsPluginEntry>()
            ));
        }
        if entry.abi_major != PLUGIN_API_VERSION {
            return Err(format!(
                "Incompatible native plugin ABI for {}: got v{}, host supports v{PLUGIN_API_VERSION}",
                manifest.id, entry.abi_major
            ));
        }
        let Some(get_factory) = entry.get_factory else {
            return Err(format!(
                "Plugin {} entry is missing get_factory",
                manifest.id
            ));
        };

        let c_factory = CString::new(CAP_PLUGIN_FACTORY_V1).unwrap();
        let factory_ptr =
            unsafe { get_factory(c_factory.as_ptr()) } as *const MaitilsPluginFactoryV1;
        if factory_ptr.is_null() {
            return Err(format!(
                "Plugin {} does not export {CAP_PLUGIN_FACTORY_V1}",
                manifest.id
            ));
        }
        let factory = unsafe { &*factory_ptr };
        if (factory.struct_size as usize) < size_of::<MaitilsPluginFactoryV1>() {
            return Err(format!(
                "Plugin {} factory struct_size too small",
                manifest.id
            ));
        }
        let Some(get_manifest_json) = factory.get_manifest_json else {
            return Err(format!(
                "Plugin {} factory is missing get_manifest_json",
                manifest.id
            ));
        };
        let manifest_buf = unsafe { get_manifest_json() };
        if manifest_buf.ptr.is_null() || manifest_buf.len == 0 {
            return Err(format!(
                "Plugin {} returned empty manifest JSON",
                manifest.id
            ));
        }
        let live_json = unsafe { manifest_buf.into_string_lossy() };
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
        super::manager::validate_manifest_contracts(&live_manifest)?;

        let Some(create_plugin) = factory.create_plugin else {
            return Err(format!(
                "Plugin {} factory is missing create_plugin",
                manifest.id
            ));
        };

        let participant = BusParticipant::plugin(
            live_manifest.id.clone(),
            live_manifest.has_permission("bus.publish_any"),
        );
        let mut host_box = Box::new(BoundHostContext {
            bus: Arc::clone(&bus),
            participant: participant.clone(),
            config_hooks,
            ui_caps,
        });
        let raw_host = Box::new(host_box.as_raw_host());

        // Auto-register static manifest contracts on the Neutral PluginBus before create/init.
        for contract in &live_manifest.contracts {
            let desc_bytes = serde_json::to_vec(&contract.descriptor).unwrap_or_else(|_| b"{}".to_vec());
            if let Err(err) = bus.advertise_contract(
                &participant,
                &contract.contract_type,
                &contract.id,
                &desc_bytes,
            ) {
                bus.unregister_owner(&live_manifest.id);
                return Err(err);
            }
        }

        let plugin_ptr = unsafe { create_plugin(raw_host.as_ref(), ptr::null()) };
        if plugin_ptr.is_null() {
            bus.unregister_owner(&live_manifest.id);
            return Err(format!("Plugin {} create_plugin returned NULL", manifest.id));
        }
        let plugin = unsafe { &*plugin_ptr };
        if (plugin.struct_size as usize) < size_of::<MaitilsPlugin>() {
            bus.unregister_owner(&live_manifest.id);
            unsafe {
                if let Some(destroy_fn) = plugin.destroy {
                    destroy_fn(plugin_ptr);
                }
            }
            return Err(format!(
                "Plugin {} instance struct_size too small",
                manifest.id
            ));
        }

        let init_ok = unsafe { plugin.init.map(|f| f(plugin_ptr)).unwrap_or(true) };
        if !init_ok {
            bus.unregister_owner(&live_manifest.id);
            unsafe {
                if let Some(destroy_fn) = plugin.destroy {
                    destroy_fn(plugin_ptr);
                }
            }
            return Err(format!("Plugin {} init() returned false", manifest.id));
        }

        let start_ok = unsafe { plugin.start.map(|f| f(plugin_ptr)).unwrap_or(true) };
        if !start_ok {
            bus.unregister_owner(&live_manifest.id);
            unsafe {
                if let Some(destroy_fn) = plugin.destroy {
                    destroy_fn(plugin_ptr);
                }
            }
            return Err(format!("Plugin {} start() returned false", manifest.id));
        }

        let ui_vtable = unsafe {
            if let Some(get_ext) = plugin.get_extension {
                let c_ui = CString::new(CAP_PLUGIN_UI_DECLARATIVE_V1).unwrap();
                let candidate =
                    get_ext(plugin_ptr, c_ui.as_ptr()) as *const MaitilsPluginDeclarativeUiV1;
                if !candidate.is_null()
                    && ((*candidate).struct_size as usize) >= size_of::<MaitilsPluginDeclarativeUiV1>()
                {
                    candidate
                } else {
                    ptr::null()
                }
            } else {
                ptr::null()
            }
        };

        // Wire optional lazy topic-interest forwarding for `<plugin_id>.*`.
        unsafe {
            if let Some(get_ext) = plugin.get_extension {
                let c_int = CString::new(CAP_PLUGIN_BUS_INTEREST_V1).unwrap();
                let int_ptr =
                    get_ext(plugin_ptr, c_int.as_ptr()) as *const MaitilsPluginBusInterestV1;
                if !int_ptr.is_null()
                    && ((*int_ptr).struct_size as usize) >= size_of::<MaitilsPluginBusInterestV1>()
                {
                    if let Some(notify_fn) = (*int_ptr).on_topic_interest {
                        let p_addr = plugin_ptr as usize;
                        let prefix = format!("{}.*", live_manifest.id);
                        let _ = bus.watch_interest(
                            &participant,
                            &prefix,
                            Arc::new(move |topic, count| {
                                if let Ok(c_topic) = CString::new(topic) {
                                    notify_fn(p_addr as *mut MaitilsPlugin, c_topic.as_ptr(), count);
                                }
                            }),
                        );
                    }
                }
            }
        }

        Ok(Arc::new(LoadedNativePlugin {
            plugin_id: manifest.id.clone(),
            bus,
            pointers: RwLock::new(PluginPointers {
                plugin_ptr,
                ui_vtable,
                host_box: Some(host_box),
                raw_host: Some(raw_host),
                library: Some(library),
            }),
            manifest_json: live_json,
        }))
    }

    /// Unloads `plugin_id` in strict order (`bus.unregister_owner` -> `stop` -> `destroy` -> `dlclose`).
    pub fn unload(&mut self, plugin_id: &str) -> bool {
        if let Some(loaded) = self.loaded.remove(plugin_id) {
            loaded.teardown();
            drop(loaded);
            true
        } else {
            false
        }
    }

    /// Invokes `render_ui` on a loaded plugin's declarative UI extension.
    pub fn render_ui_json(&self, plugin_id: &str, context_json: &str) -> Result<String, String> {
        let plugin = self
            .loaded
            .get(plugin_id)
            .ok_or_else(|| format!("Plugin {plugin_id} is not loaded"))?;
        plugin.invoke_render_ui(context_json)
    }

    /// Invokes `handle_event` on a loaded plugin's declarative UI extension.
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
