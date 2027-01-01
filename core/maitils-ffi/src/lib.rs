//! QueryInterface-first C ABI bridge exposing `maitils-core` and Neutral `PluginBus`
//! to native macOS (Swift), Windows (C# .NET), and Linux shells.
//!
//! Top-level symbols:
//! - `maitils_runtime_new`
//! - `maitils_runtime_free`
//! - `maitils_runtime_get_extension`
//! - `maitils_string_free`
//! - `maitils_buffer_free`

use std::collections::{BTreeMap, HashSet};
use std::ffi::{c_char, c_void, CStr, CString};
use std::mem::size_of;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::slice;
use std::sync::{Arc, Condvar, Mutex};

use maitils_abi::{
    MaitilsBusDiscoverFn, MaitilsBusEventFn, MaitilsBusReplyFn, MaitilsBusRpcFn,
    MaitilsBusTopologyFn, MaitilsByteSlice, MaitilsExtHeader, MaitilsOwnedBuffer,
    CAP_CORE_AUTOMATION_V1, CAP_CORE_BUS_V1, CAP_CORE_CLIPBOARD_V1, CAP_CORE_CONFIG_V1,
    CAP_CORE_PLUGINS_V1, CAP_CORE_SUPERKEY_V1, CAP_CORE_WORKSPACE_V1,
};
use maitils_core::bus::{
    emit_c_reply, visit_c_contracts, wrap_c_event_handler, wrap_c_rpc_handler,
    wrap_c_topology_handler, BoundConfigHooks, BusParticipant, NeutralPluginBus,
};
use maitils_core::clipboard::{
    ClipboardAction, ClipboardConfig, ClipboardEngine, ClipboardEntryView, ClipboardStatus,
    HotkeyBinding,
};
use maitils_core::config::{
    default_config_directory, default_data_directory, plugins_directory, ConfigStore,
    GeneralConfig,
};
use maitils_core::modules::{builtin_descriptors, ModuleDescriptor};
use maitils_core::plugins::{
    InstalledPluginInfo, NativePluginLoader, PluginCrashGuard, PluginManager, QuarantinedPlugin,
    PLUGIN_API_VERSION,
};
use maitils_core::superkey::{
    SuperKeyActionKind, SuperKeyConfig, SuperKeyEngine, SuperKeyEventKind, SuperKeyStatus,
};
use maitils_core::workspace::{sanitize_profile_id, WorkspaceProfile};
use serde::Serialize;

/// C-ABI representation of a zero-allocation `Super Key` decision.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MaitilsSuperKeyAction {
    pub kind: u8,
    pub modifier_mask: u8,
    pub tap_key_code: u16,
}

impl MaitilsSuperKeyAction {
    const PASS_THROUGH: Self = Self {
        kind: SuperKeyActionKind::PassThrough as u8,
        modifier_mask: 0,
        tap_key_code: 0,
    };
}

/// Core extension vtable structs mirroring `core/maitils-ffi/include/maitils.h`.
#[repr(C)]
pub struct MaitilsCoreBusV1 {
    pub struct_size: u32,
    pub subscribe: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            Option<MaitilsBusEventFn>,
            *mut c_void,
        ) -> u64,
    >,
    pub unsubscribe: Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64)>,
    pub publish: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            MaitilsByteSlice,
            *const c_char,
            *const MaitilsExtHeader,
        ) -> bool,
    >,
    pub subscriber_count: Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> u32>,
    pub register_rpc: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            Option<MaitilsBusRpcFn>,
            *mut c_void,
        ) -> bool,
    >,
    pub unregister_rpc: Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char)>,
    pub call_rpc: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            MaitilsByteSlice,
            *const c_char,
            Option<MaitilsBusReplyFn>,
            *mut c_void,
            *const MaitilsExtHeader,
        ) -> bool,
    >,
    pub advertise_contract: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            *const c_char,
            MaitilsByteSlice,
        ) -> bool,
    >,
    pub withdraw_contract:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char, *const c_char)>,
    pub discover_contracts: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            Option<MaitilsBusDiscoverFn>,
            *mut c_void,
        ),
    >,
    pub watch_topology: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            Option<MaitilsBusTopologyFn>,
            *mut c_void,
        ) -> u64,
    >,
    pub unwatch_topology: Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64)>,
}

#[repr(C)]
pub struct MaitilsCorePluginsV1 {
    pub struct_size: u32,
    pub list_installed_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub install_archive_json: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            *const c_char,
            *const c_char,
        ) -> *mut c_char,
    >,
    pub uninstall_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub load_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub unload_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub render_ui_json: Option<
        unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char, *const c_char) -> *mut c_char,
    >,
    pub handle_event_json: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            *const c_char,
            *const c_char,
        ) -> *mut c_char,
    >,
    pub quarantined_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub crash_guard_begin_json: Option<
        unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char, *const c_char) -> *mut c_char,
    >,
    pub crash_guard_end_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub clear_quarantine_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    /// Optional additive field (`M-04`): JSON array of supported UI/effect capability IDs (`null` clears).
    pub set_supported_ui_kinds_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> bool>,
}

#[repr(C)]
pub struct MaitilsCoreConfigV1 {
    pub struct_size: u32,
    pub get_state_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub reload_config: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub save_general_config_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub search_modules_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub plugin_config_read_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub plugin_config_write_json: Option<
        unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char, *const c_char) -> *mut c_char,
    >,
}

#[repr(C)]
pub struct MaitilsCoreSuperKeyV1 {
    pub struct_size: u32,
    pub handle_key:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, u8, u64) -> MaitilsSuperKeyAction>,
    pub reset_state: Option<unsafe extern "C" fn(*mut MaitilsRuntime)>,
    pub save_config_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub reset_defaults: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
}

#[repr(C)]
pub struct MaitilsCoreClipboardV1 {
    pub struct_size: u32,
    pub save_config_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub reset_defaults: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub record_text: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            *const c_char,
            u64,
        ) -> *mut c_char,
    >,
    pub record_files_json: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const c_char,
            *const c_char,
            u64,
        ) -> *mut c_char,
    >,
    pub record_image: Option<
        unsafe extern "C" fn(
            *mut MaitilsRuntime,
            *const u8,
            usize,
            *const c_char,
            *const c_char,
            *const c_char,
            u64,
        ) -> *mut c_char,
    >,
    pub search_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub fifo_next_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub clear_fifo: Option<unsafe extern "C" fn(*mut MaitilsRuntime) -> *mut c_char>,
    pub move_entry:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64, u64) -> *mut c_char>,
    pub set_custom_order_json:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, *const c_char) -> *mut c_char>,
    pub get_entry_json: Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64) -> *mut c_char>,
    pub update_text:
        Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64, *const c_char) -> *mut c_char>,
    pub toggle_pin: Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64) -> *mut c_char>,
    pub delete_entry: Option<unsafe extern "C" fn(*mut MaitilsRuntime, u64) -> *mut c_char>,
    pub clear_history: Option<unsafe extern "C" fn(*mut MaitilsRuntime, bool) -> *mut c_char>,
    pub flush: Option<unsafe extern "C" fn(*mut MaitilsRuntime)>,
}

#[repr(C)]
pub struct MaitilsCoreAutomationV1 {
    pub struct_size: u32,
    pub evaluate_json:
        Option<unsafe extern "C" fn(*const c_char, *const c_char, *const c_char) -> *mut c_char>,
    pub validate_expr: Option<unsafe extern "C" fn(*const c_char, u32) -> *mut c_char>,
    pub migrate_legacy_json: Option<unsafe extern "C" fn(*const c_char) -> *mut c_char>,
}

#[repr(C)]
pub struct MaitilsCoreWorkspaceV1 {
    pub struct_size: u32,
    pub sanitize_id: Option<unsafe extern "C" fn(*const c_char) -> *mut c_char>,
    pub parse_toml_json:
        Option<unsafe extern "C" fn(*const c_char, *const c_char) -> *mut c_char>,
    pub serialize_toml_json: Option<unsafe extern "C" fn(*const c_char) -> *mut c_char>,
}

/* -------------------------------------------------------------------------- */
/* Runtime State                                                              */
/* -------------------------------------------------------------------------- */

struct RuntimeInner {
    store: ConfigStore,
    superkey: SuperKeyEngine,
    clipboard: ClipboardEngine,
    plugins: PluginManager,
    crash_guard: PluginCrashGuard,
}

/// Opaque handle exported across the C ABI.
///
/// `bus` and `plugin_loader` live OUTSIDE `inner` so plugin FFI calls and bus callbacks
/// never hold `inner` (eliminating ABBA and same-thread re-entrant deadlocks).
pub struct MaitilsRuntime {
    bus: Arc<NeutralPluginBus>,
    config_dir: PathBuf,
    plugin_loader: Mutex<NativePluginLoader>,
    loading_plugins: Mutex<HashSet<String>>,
    loading_cv: Condvar,
    supported_ui_kinds: Arc<std::sync::RwLock<Option<HashSet<String>>>>,
    inner: Mutex<RuntimeInner>,
}

#[derive(Serialize)]
struct RuntimeStateSnapshot {
    config_dir: String,
    general_config_path: String,
    superkey_config_path: String,
    clipboard_config_path: String,
    plugins_dir: String,
    plugin_registry_url: String,
    plugin_registry_urls: Vec<String>,
    plugin_toggle_hotkeys: BTreeMap<String, HotkeyBinding>,
    keep_dock_icon_when_closed: bool,
    plugin_api_version: u32,
    last_config_error: Option<String>,
    last_saved_unix_ms: Option<u64>,
    descriptors: Vec<ModuleDescriptor>,
    superkey_config: SuperKeyConfig,
    superkey_status: SuperKeyStatus,
    clipboard_config: ClipboardConfig,
    clipboard_status: ClipboardStatus,
}

#[derive(Serialize)]
struct OperationResult {
    ok: bool,
    changed: bool,
    error: Option<String>,
    superkey_reconfigure_needed: bool,
    clipboard_reconfigure_needed: bool,
    state: RuntimeStateSnapshot,
}

#[derive(Serialize)]
struct ClipboardRecordResult {
    recorded: bool,
    status: ClipboardStatus,
}

#[derive(Serialize)]
struct ClipboardReorderResult {
    changed: bool,
    status: ClipboardStatus,
}

#[derive(Serialize)]
struct PluginOperationResult {
    ok: bool,
    error: Option<String>,
    installed: Option<InstalledPluginInfo>,
    removed: bool,
}

#[derive(Serialize)]
struct NativePluginCallResult {
    ok: bool,
    error: Option<String>,
    payload: Option<String>,
}

#[derive(Serialize)]
struct PluginConfigEnvelope {
    ok: bool,
    path: String,
    config: String,
    error: Option<String>,
}

impl RuntimeInner {
    fn snapshot(&self) -> RuntimeStateSnapshot {
        let general = self.store.general();
        RuntimeStateSnapshot {
            config_dir: self.store.config_dir().to_string_lossy().into_owned(),
            general_config_path: self.store.general_path().to_string_lossy().into_owned(),
            superkey_config_path: self.store.superkey_path().to_string_lossy().into_owned(),
            clipboard_config_path: self.store.clipboard_path().to_string_lossy().into_owned(),
            plugins_dir: self.plugins.plugins_dir().to_string_lossy().into_owned(),
            plugin_registry_url: general.plugin_registry_url.clone(),
            plugin_registry_urls: general.effective_registry_urls(),
            plugin_toggle_hotkeys: general.plugin_toggle_hotkeys.clone(),
            keep_dock_icon_when_closed: general.keep_dock_icon_when_closed,
            plugin_api_version: PLUGIN_API_VERSION,
            last_config_error: self.store.last_error().map(str::to_string),
            last_saved_unix_ms: self.store.last_saved_unix_ms(),
            descriptors: builtin_descriptors(),
            superkey_config: self.superkey.config().clone(),
            superkey_status: self.superkey.status(),
            clipboard_config: self.clipboard.config().clone(),
            clipboard_status: self.clipboard.status(),
        }
    }

    fn persist_superkey(&mut self) -> Result<(), String> {
        let next = self.superkey.config().clone();
        self.store.save_superkey(next)
    }

    fn persist_clipboard(&mut self) -> Result<(), String> {
        let next = self.clipboard.config().clone();
        self.store.save_clipboard(next)
    }

    fn operation_json(
        &self,
        ok: bool,
        changed: bool,
        error: Option<String>,
        superkey_reconfigure_needed: bool,
        clipboard_reconfigure_needed: bool,
    ) -> String {
        to_json(&OperationResult {
            ok,
            changed,
            error,
            superkey_reconfigure_needed,
            clipboard_reconfigure_needed,
            state: self.snapshot(),
        })
    }
}

/* -------------------------------------------------------------------------- */
/* Top-Level Core C-ABI Entry Points                                          */
/* -------------------------------------------------------------------------- */

#[no_mangle]
pub extern "C" fn maitils_runtime_new(config_dir: *const c_char) -> *mut MaitilsRuntime {
    let result = catch_unwind(|| {
        let custom_dir = read_optional_str(config_dir).filter(|s| !s.trim().is_empty());
        let (dir, data_dir) = match custom_dir {
            Some(raw) => {
                let path = PathBuf::from(raw);
                let resolved = if path.extension().and_then(|e| e.to_str()) == Some("toml") {
                    path.parent()
                        .map(PathBuf::from)
                        .unwrap_or_else(default_config_directory)
                } else {
                    path
                };
                let isolated_data = resolved.join(".data");
                (resolved, isolated_data)
            }
            None => (default_config_directory(), default_data_directory()),
        };

        let store = ConfigStore::open(dir.clone());
        let superkey = SuperKeyEngine::new(store.superkey().clone());
        let plugins_dir = plugins_directory(&data_dir);
        let plugins = PluginManager::new(plugins_dir.clone());
        let (crash_guard, _) = PluginCrashGuard::open(plugins_dir);
        let clipboard = ClipboardEngine::new(store.clipboard().clone(), data_dir);
        let bus = NeutralPluginBus::new();
        let plugin_loader = NativePluginLoader::new(Arc::clone(&bus));
        Box::into_raw(Box::new(MaitilsRuntime {
            bus,
            config_dir: dir,
            plugin_loader: Mutex::new(plugin_loader),
            loading_plugins: Mutex::new(HashSet::new()),
            loading_cv: Condvar::new(),
            supported_ui_kinds: Arc::new(std::sync::RwLock::new(None)),
            inner: Mutex::new(RuntimeInner {
                store,
                superkey,
                clipboard,
                plugins,
                crash_guard,
            }),
        }))
    });
    result.unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn maitils_runtime_free(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(|| unsafe {
        let boxed = Box::from_raw(runtime);
        if let Ok(mut inner) = boxed.inner.lock() {
            let _ = inner.clipboard.flush_if_dirty();
        }
        // Drain loaded plugins under the loader lock, then tear down and dlclose outside all locks.
        let drained = boxed
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain_all();
        for loaded in drained {
            loaded.teardown();
            drop(loaded);
        }
        boxed.bus.unregister_owner("host");
        drop(boxed);
    });
}

#[no_mangle]
pub extern "C" fn maitils_runtime_get_extension(
    runtime: *mut MaitilsRuntime,
    cap_id: *const c_char,
) -> *const c_void {
    if runtime.is_null() || cap_id.is_null() {
        return ptr::null();
    }
    catch_unwind(|| {
        let Some(cap) = read_optional_str(cap_id) else {
            return ptr::null();
        };
        match cap.as_str() {
            CAP_CORE_BUS_V1 => &CORE_BUS_VTABLE as *const MaitilsCoreBusV1 as *const c_void,
            CAP_CORE_PLUGINS_V1 => {
                &CORE_PLUGINS_VTABLE as *const MaitilsCorePluginsV1 as *const c_void
            }
            CAP_CORE_CONFIG_V1 => {
                &CORE_CONFIG_VTABLE as *const MaitilsCoreConfigV1 as *const c_void
            }
            CAP_CORE_SUPERKEY_V1 => {
                &CORE_SUPERKEY_VTABLE as *const MaitilsCoreSuperKeyV1 as *const c_void
            }
            CAP_CORE_CLIPBOARD_V1 => {
                &CORE_CLIPBOARD_VTABLE as *const MaitilsCoreClipboardV1 as *const c_void
            }
            CAP_CORE_AUTOMATION_V1 => {
                &CORE_AUTOMATION_VTABLE as *const MaitilsCoreAutomationV1 as *const c_void
            }
            CAP_CORE_WORKSPACE_V1 => {
                &CORE_WORKSPACE_VTABLE as *const MaitilsCoreWorkspaceV1 as *const c_void
            }
            _ => ptr::null(),
        }
    })
    .unwrap_or(ptr::null())
}

#[no_mangle]
pub extern "C" fn maitils_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(|| unsafe {
        drop(CString::from_raw(ptr));
    });
}

#[no_mangle]
pub extern "C" fn maitils_buffer_free(mut buf: MaitilsOwnedBuffer) {
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        buf.free();
    }));
}

/* -------------------------------------------------------------------------- */
/* Helpers                                                                    */
/* -------------------------------------------------------------------------- */

fn with_runtime<F>(runtime: *mut MaitilsRuntime, f: F) -> *mut c_char
where
    F: FnOnce(&mut RuntimeInner) -> String,
{
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        into_c_string(f(&mut inner))
    }))
    .unwrap_or(ptr::null_mut())
}

fn read_optional_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    Some(cstr.to_string_lossy().into_owned())
}

fn to_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| "{}".to_string())
}

fn into_c_string(text: String) -> *mut c_char {
    let safe = if text.contains('\0') {
        text.replace('\0', "")
    } else {
        text
    };
    CString::new(safe)
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

fn make_plugin_config_hooks(config_dir: PathBuf) -> BoundConfigHooks {
    let read_dir = config_dir.clone();
    let write_dir = config_dir;
    BoundConfigHooks {
        read: Box::new(move |plugin_id| {
            match ConfigStore::read_plugin_config_file(&read_dir, plugin_id) {
                Ok((_, val)) => to_json(&val),
                Err(_) => "{}".to_string(),
            }
        }),
        write: Box::new(move |plugin_id, json_text| {
            let Ok(val) = serde_json::from_str::<serde_json::Value>(json_text) else {
                return "{\"ok\":false,\"error\":\"Invalid JSON\"}".to_string();
            };
            match ConfigStore::write_plugin_config_file(&write_dir, plugin_id, &val) {
                Ok(_) => "{\"ok\":true}".to_string(),
                Err(err) => to_json(&serde_json::json!({ "ok": false, "error": err })),
            }
        }),
    }
}

/* -------------------------------------------------------------------------- */
/* Core Bus Vtable (`maitils.core.bus/1`)                                     */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_bus_subscribe(
    runtime: *mut MaitilsRuntime,
    topic_pattern: *const c_char,
    cb: Option<MaitilsBusEventFn>,
    user_data: *mut c_void,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return 0;
        }
        let (Some(pattern), Some(cb)) = (read_optional_str(topic_pattern), cb) else {
            return 0;
        };
        let handle = &*runtime;
        handle
            .bus
            .subscribe(&BusParticipant::host(), &pattern, wrap_c_event_handler(cb, user_data))
            .unwrap_or(0)
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn core_bus_unsubscribe(runtime: *mut MaitilsRuntime, sub_id: u64) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !runtime.is_null() {
            (&*runtime).bus.unsubscribe(&BusParticipant::host(), sub_id);
        }
    }));
}

unsafe extern "C" fn core_bus_publish(
    runtime: *mut MaitilsRuntime,
    topic: *const c_char,
    payload: MaitilsByteSlice,
    content_type: *const c_char,
    ext: *const MaitilsExtHeader,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return false;
        }
        let Some(topic_str) = read_optional_str(topic) else {
            return false;
        };
        let ct = read_optional_str(content_type).unwrap_or_else(|| "application/json".into());
        (&*runtime)
            .bus
            .publish(&BusParticipant::host(), &topic_str, payload.as_bytes(), &ct, ext)
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn core_bus_subscriber_count(
    runtime: *mut MaitilsRuntime,
    topic: *const c_char,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return 0;
        }
        let Some(topic_str) = read_optional_str(topic) else {
            return 0;
        };
        (&*runtime).bus.subscriber_count(&topic_str)
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn core_bus_register_rpc(
    runtime: *mut MaitilsRuntime,
    endpoint: *const c_char,
    cb: Option<MaitilsBusRpcFn>,
    user_data: *mut c_void,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return false;
        }
        let (Some(ep), Some(cb)) = (read_optional_str(endpoint), cb) else {
            return false;
        };
        (&*runtime)
            .bus
            .register_rpc(&BusParticipant::host(), &ep, wrap_c_rpc_handler(cb, user_data))
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn core_bus_unregister_rpc(runtime: *mut MaitilsRuntime, endpoint: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !runtime.is_null() {
            if let Some(ep) = read_optional_str(endpoint) {
                (&*runtime).bus.unregister_rpc(&BusParticipant::host(), &ep);
            }
        }
    }));
}

unsafe extern "C" fn core_bus_call_rpc(
    runtime: *mut MaitilsRuntime,
    endpoint: *const c_char,
    req: MaitilsByteSlice,
    content_type: *const c_char,
    reply_fn: Option<MaitilsBusReplyFn>,
    reply_ctx: *mut c_void,
    ext: *const MaitilsExtHeader,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return false;
        }
        let Some(ep) = read_optional_str(endpoint) else {
            return false;
        };
        let ct = read_optional_str(content_type).unwrap_or_else(|| "application/json".into());
        let reply = (&*runtime).bus.call_rpc(&ep, req.as_bytes(), &ct, ext);
        emit_c_reply(reply, reply_fn, reply_ctx)
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn core_bus_advertise_contract(
    runtime: *mut MaitilsRuntime,
    contract_type: *const c_char,
    entry_id: *const c_char,
    descriptor_json: MaitilsByteSlice,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return false;
        }
        let (Some(ct), Some(id)) = (read_optional_str(contract_type), read_optional_str(entry_id))
        else {
            return false;
        };
        (&*runtime)
            .bus
            .advertise_contract(&BusParticipant::host(), &ct, &id, descriptor_json.as_bytes())
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn core_bus_withdraw_contract(
    runtime: *mut MaitilsRuntime,
    contract_type: *const c_char,
    entry_id: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !runtime.is_null() {
            if let (Some(ct), Some(id)) =
                (read_optional_str(contract_type), read_optional_str(entry_id))
            {
                (&*runtime)
                    .bus
                    .withdraw_contract(&BusParticipant::host(), &ct, &id);
            }
        }
    }));
}

unsafe extern "C" fn core_bus_discover_contracts(
    runtime: *mut MaitilsRuntime,
    contract_type: *const c_char,
    cb: Option<MaitilsBusDiscoverFn>,
    user_data: *mut c_void,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return;
        }
        let ct = read_optional_str(contract_type).unwrap_or_else(|| "*".into());
        let found = (&*runtime).bus.discover_contracts(&ct);
        visit_c_contracts(found, cb, user_data);
    }));
}

unsafe extern "C" fn core_bus_watch_topology(
    runtime: *mut MaitilsRuntime,
    cb: Option<MaitilsBusTopologyFn>,
    user_data: *mut c_void,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        if runtime.is_null() {
            return 0;
        }
        let Some(cb) = cb else { return 0 };
        (&*runtime)
            .bus
            .watch_topology(&BusParticipant::host(), wrap_c_topology_handler(cb, user_data))
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn core_bus_unwatch_topology(runtime: *mut MaitilsRuntime, watch_id: u64) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !runtime.is_null() {
            (&*runtime)
                .bus
                .unwatch_topology(&BusParticipant::host(), watch_id);
        }
    }));
}

static CORE_BUS_VTABLE: MaitilsCoreBusV1 = MaitilsCoreBusV1 {
    struct_size: size_of::<MaitilsCoreBusV1>() as u32,
    subscribe: Some(core_bus_subscribe),
    unsubscribe: Some(core_bus_unsubscribe),
    publish: Some(core_bus_publish),
    subscriber_count: Some(core_bus_subscriber_count),
    register_rpc: Some(core_bus_register_rpc),
    unregister_rpc: Some(core_bus_unregister_rpc),
    call_rpc: Some(core_bus_call_rpc),
    advertise_contract: Some(core_bus_advertise_contract),
    withdraw_contract: Some(core_bus_withdraw_contract),
    discover_contracts: Some(core_bus_discover_contracts),
    watch_topology: Some(core_bus_watch_topology),
    unwatch_topology: Some(core_bus_unwatch_topology),
};

/* -------------------------------------------------------------------------- */
/* Core Plugins Vtable (`maitils.core.plugins/1`)                             */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_plugins_list_installed(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| to_json(&inner.plugins.list_installed()))
}

unsafe extern "C" fn core_plugins_install_archive(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    archive_path: *const c_char,
    expected_sha256: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing plugin_id".to_string()),
                installed: None,
                removed: false,
            }));
        };
        let Some(archive) = read_optional_str(archive_path) else {
            return into_c_string(to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing archive_path".to_string()),
                installed: None,
                removed: false,
            }));
        };
        let sha = read_optional_str(expected_sha256).unwrap_or_default();

        // Always unload an active plugin outside all locks before overwriting its bundle (H-02).
        let active = handle
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take_loaded(&id);
        if let Some(loaded) = active {
            loaded.teardown();
            drop(loaded);
        }

        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        let json = match inner
            .plugins
            .install_from_archive(&id, &PathBuf::from(archive), &sha)
        {
            Ok(info) => {
                let _ = inner.crash_guard.clear_quarantine(&id);
                to_json(&PluginOperationResult {
                    ok: true,
                    error: None,
                    installed: Some(info),
                    removed: false,
                })
            }
            Err(message) => to_json(&PluginOperationResult {
                ok: false,
                error: Some(message),
                installed: None,
                removed: false,
            }),
        };
        into_c_string(json)
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_uninstall(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing plugin_id".to_string()),
                installed: None,
                removed: false,
            }));
        };

        let active = handle
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take_loaded(&id);
        if let Some(loaded) = active {
            loaded.teardown();
            drop(loaded);
        }

        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        let _ = inner.crash_guard.clear_quarantine(&id);
        let json = match inner.plugins.uninstall(&id) {
            Ok(removed) => to_json(&PluginOperationResult {
                ok: true,
                error: None,
                installed: None,
                removed,
            }),
            Err(message) => to_json(&PluginOperationResult {
                ok: false,
                error: Some(message),
                installed: None,
                removed: false,
            }),
        };
        into_c_string(json)
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_load(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            }));
        };

        // Serialize concurrent loads of the same plugin ID without holding `inner` or `plugin_loader`.
        struct LoadingGuard<'a> {
            set: &'a Mutex<HashSet<String>>,
            cv: &'a Condvar,
            id: String,
        }
        impl Drop for LoadingGuard<'_> {
            fn drop(&mut self) {
                let mut set = self.set.lock().unwrap_or_else(|e| e.into_inner());
                set.remove(&self.id);
                self.cv.notify_all();
            }
        }
        let _loading_guard = {
            let mut set = handle
                .loading_plugins
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            while set.contains(&id) {
                set = handle.loading_cv.wait(set).unwrap_or_else(|e| e.into_inner());
            }
            if let Some(existing) = handle
                .plugin_loader
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get_loaded(&id)
            {
                return into_c_string(to_json(&NativePluginCallResult {
                    ok: true,
                    error: None,
                    payload: Some(existing.manifest_json().to_string()),
                }));
            }
            set.insert(id.clone());
            LoadingGuard {
                set: &handle.loading_plugins,
                cv: &handle.loading_cv,
                id: id.clone(),
            }
        };

        // Snapshot metadata and mark crash-guard under `inner`, then drop `inner` before loading.
        let info = {
            let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(record) = inner.crash_guard.quarantined_entry(&id) {
                return into_c_string(to_json(&NativePluginCallResult {
                    ok: false,
                    error: Some(format!("Disabled after previous crash: {}", record.reason)),
                    payload: None,
                }));
            }
            let Some(info) = inner.plugins.list_installed().into_iter().find(|p| p.id == id) else {
                return into_c_string(to_json(&NativePluginCallResult {
                    ok: false,
                    error: Some(format!("Plugin {id} is not installed")),
                    payload: None,
                }));
            };
            let _ = inner.crash_guard.begin_operation(&id, "load");
            info
        };

        let config_dir = handle.config_dir.clone();
        let ui_caps_store = Arc::clone(&handle.supported_ui_kinds);
        let ui_caps: maitils_core::bus::UiCapsCheck = Box::new(move |kind: &str| {
            let guard = ui_caps_store.read().unwrap_or_else(|e| e.into_inner());
            match guard.as_ref() {
                Some(allowed) => allowed.contains(kind),
                None => true,
            }
        });
        let load_res = maitils_core::plugins::NativePluginLoader::instantiate_plugin(
            Arc::clone(&handle.bus),
            &PathBuf::from(&info.bundle_path),
            &info.manifest,
            Some(make_plugin_config_hooks(config_dir)),
            Some(ui_caps),
        );

        let result_json = match load_res {
            Ok(loaded) => {
                let insert_res = handle
                    .plugin_loader
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert_loaded(id.clone(), loaded);
                let manifest_json = match insert_res {
                    Ok(inserted) => inserted.manifest_json().to_string(),
                    Err(existing) => existing.manifest_json().to_string(),
                };
                to_json(&NativePluginCallResult {
                    ok: true,
                    error: None,
                    payload: Some(manifest_json),
                })
            }
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        };

        {
            let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
            let _ = inner.crash_guard.end_operation(&id);
        }
        into_c_string(result_json)
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_unload(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            }));
        };
        let active = handle
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take_loaded(&id);
        if let Some(loaded) = active {
            loaded.teardown();
            drop(loaded);
        }
        into_c_string(to_json(&NativePluginCallResult {
            ok: true,
            error: None,
            payload: None,
        }))
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_render_ui(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    context_json: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            }));
        };
        let loaded = handle
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_loaded(&id);
        let Some(loaded) = loaded else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some(format!("Plugin {id} is not loaded")),
                payload: None,
            }));
        };
        let ctx = read_optional_str(context_json).unwrap_or_else(|| "{}".into());
        let json = match loaded.invoke_render_ui(&ctx) {
            Ok(payload) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: Some(payload),
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        };
        into_c_string(json)
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_handle_event(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    context_json: *const c_char,
    event_json: *const c_char,
) -> *mut c_char {
    if runtime.is_null() {
        return ptr::null_mut();
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let Some(id) = read_optional_str(plugin_id) else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            }));
        };
        let loaded = handle
            .plugin_loader
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_loaded(&id);
        let Some(loaded) = loaded else {
            return into_c_string(to_json(&NativePluginCallResult {
                ok: false,
                error: Some(format!("Plugin {id} is not loaded")),
                payload: None,
            }));
        };
        let ctx = read_optional_str(context_json).unwrap_or_else(|| "{}".into());
        let ev = read_optional_str(event_json).unwrap_or_else(|| "{}".into());
        let json = match loaded.invoke_handle_event(&ctx, &ev) {
            Ok(payload) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: Some(payload),
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        };
        into_c_string(json)
    }))
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_plugins_quarantined(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let items: Vec<QuarantinedPlugin> =
            inner.crash_guard.quarantined_map().values().cloned().collect();
        to_json(&items)
    })
}

unsafe extern "C" fn core_plugins_crash_guard_begin(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    phase: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            });
        };
        let phase_str = read_optional_str(phase).unwrap_or_else(|| "load".into());
        match inner.crash_guard.begin_operation(&id, &phase_str) {
            Ok(()) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: None,
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        }
    })
}

unsafe extern "C" fn core_plugins_crash_guard_end(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            });
        };
        match inner.crash_guard.end_operation(&id) {
            Ok(()) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: None,
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        }
    })
}

unsafe extern "C" fn core_plugins_clear_quarantine(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            });
        };
        match inner.crash_guard.clear_quarantine(&id) {
            Ok(removed) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: Some(if removed { "cleared" } else { "noop" }.into()),
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        }
    })
}

unsafe extern "C" fn core_plugins_set_supported_ui_kinds(
    runtime: *mut MaitilsRuntime,
    kinds_json: *const c_char,
) -> bool {
    if runtime.is_null() {
        return false;
    }
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let next = match read_optional_str(kinds_json) {
            None => None,
            Some(raw) if raw.trim().is_empty() || raw.trim() == "null" => None,
            Some(raw) => match serde_json::from_str::<Vec<String>>(&raw) {
                Ok(list) => Some(list.into_iter().collect::<HashSet<String>>()),
                Err(_) => return false,
            },
        };
        let mut guard = handle
            .supported_ui_kinds
            .write()
            .unwrap_or_else(|e| e.into_inner());
        *guard = next;
        true
    }))
    .unwrap_or(false)
}

static CORE_PLUGINS_VTABLE: MaitilsCorePluginsV1 = MaitilsCorePluginsV1 {
    struct_size: size_of::<MaitilsCorePluginsV1>() as u32,
    list_installed_json: Some(core_plugins_list_installed),
    install_archive_json: Some(core_plugins_install_archive),
    uninstall_json: Some(core_plugins_uninstall),
    load_json: Some(core_plugins_load),
    unload_json: Some(core_plugins_unload),
    render_ui_json: Some(core_plugins_render_ui),
    handle_event_json: Some(core_plugins_handle_event),
    quarantined_json: Some(core_plugins_quarantined),
    crash_guard_begin_json: Some(core_plugins_crash_guard_begin),
    crash_guard_end_json: Some(core_plugins_crash_guard_end),
    clear_quarantine_json: Some(core_plugins_clear_quarantine),
    set_supported_ui_kinds_json: Some(core_plugins_set_supported_ui_kinds),
};

/* -------------------------------------------------------------------------- */
/* Core Config Vtable (`maitils.core.config/1`)                               */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_config_get_state(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| to_json(&inner.snapshot()))
}

unsafe extern "C" fn core_config_reload(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| match inner.store.reload_all() {
        Ok(changed) => {
            if !changed {
                return inner.operation_json(true, false, None, false, false);
            }
            let sk_loaded = inner.store.superkey().clone();
            let sk_flags = inner.superkey.update_config(sk_loaded);
            let sk_reconf = sk_flags.enabled_changed || sk_flags.trigger_key_changed;

            let clip_loaded = inner.store.clipboard().clone();
            let clip_flags = inner.clipboard.update_config(clip_loaded);
            let clip_reconf = clip_flags.enabled_changed
                || clip_flags.hotkeys_changed
                || clip_flags.poll_interval_changed;

            inner.operation_json(true, true, None, sk_reconf, clip_reconf)
        }
        Err(message) => inner.operation_json(false, false, Some(message), false, false),
    })
}

unsafe extern "C" fn core_config_save_general(
    runtime: *mut MaitilsRuntime,
    config_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(config_json) else {
            return inner.operation_json(
                false,
                false,
                Some("Missing GeneralConfig JSON".into()),
                false,
                false,
            );
        };
        let parsed: GeneralConfig = match serde_json::from_str(&raw) {
            Ok(cfg) => cfg,
            Err(err) => {
                return inner.operation_json(
                    false,
                    false,
                    Some(format!("Invalid GeneralConfig JSON: {err}")),
                    false,
                    false,
                );
            }
        };
        let changed = &parsed != inner.store.general();
        match inner.store.save_general(parsed) {
            Ok(()) => inner.operation_json(true, changed, None, false, false),
            Err(err) => inner.operation_json(false, false, Some(err), false, false),
        }
    })
}

unsafe extern "C" fn core_config_search_modules(
    _runtime: *mut MaitilsRuntime,
    query: *const c_char,
) -> *mut c_char {
    catch_unwind(|| {
        let raw_query = read_optional_str(query).unwrap_or_default();
        let matches: Vec<ModuleDescriptor> = builtin_descriptors()
            .into_iter()
            .filter(|desc| desc.matches(&raw_query))
            .collect();
        into_c_string(to_json(&matches))
    })
    .unwrap_or(ptr::null_mut())
}

unsafe extern "C" fn core_config_plugin_read(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&PluginConfigEnvelope {
                ok: false,
                path: String::new(),
                config: "{}".into(),
                error: Some("Missing plugin_id".into()),
            });
        };
        match inner.store.read_plugin_config_json(&id) {
            Ok((path, val)) => to_json(&PluginConfigEnvelope {
                ok: true,
                path: path.to_string_lossy().into_owned(),
                config: to_json(&val),
                error: None,
            }),
            Err(err) => to_json(&PluginConfigEnvelope {
                ok: false,
                path: String::new(),
                config: "{}".into(),
                error: Some(err),
            }),
        }
    })
}

unsafe extern "C" fn core_config_plugin_write(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    config_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&PluginConfigEnvelope {
                ok: false,
                path: String::new(),
                config: "{}".into(),
                error: Some("Missing plugin_id".into()),
            });
        };
        let raw = read_optional_str(config_json).unwrap_or_else(|| "{}".into());
        let val: serde_json::Value = match serde_json::from_str(&raw) {
            Ok(v) => v,
            Err(err) => {
                return to_json(&PluginConfigEnvelope {
                    ok: false,
                    path: String::new(),
                    config: "{}".into(),
                    error: Some(format!("Invalid plugin config JSON: {err}")),
                });
            }
        };
        match inner.store.write_plugin_config_json(&id, &val) {
            Ok(path) => to_json(&PluginConfigEnvelope {
                ok: true,
                path: path.to_string_lossy().into_owned(),
                config: raw,
                error: None,
            }),
            Err(err) => to_json(&PluginConfigEnvelope {
                ok: false,
                path: String::new(),
                config: "{}".into(),
                error: Some(err),
            }),
        }
    })
}

static CORE_CONFIG_VTABLE: MaitilsCoreConfigV1 = MaitilsCoreConfigV1 {
    struct_size: size_of::<MaitilsCoreConfigV1>() as u32,
    get_state_json: Some(core_config_get_state),
    reload_config: Some(core_config_reload),
    save_general_config_json: Some(core_config_save_general),
    search_modules_json: Some(core_config_search_modules),
    plugin_config_read_json: Some(core_config_plugin_read),
    plugin_config_write_json: Some(core_config_plugin_write),
};

/* -------------------------------------------------------------------------- */
/* Core SuperKey Vtable (`maitils.core.superkey/1`)                           */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_superkey_handle_key(
    runtime: *mut MaitilsRuntime,
    event_kind: u8,
    timestamp_ms: u64,
) -> MaitilsSuperKeyAction {
    if runtime.is_null() {
        return MaitilsSuperKeyAction::PASS_THROUGH;
    }
    let Some(kind) = SuperKeyEventKind::from_u8(event_kind) else {
        return MaitilsSuperKeyAction::PASS_THROUGH;
    };
    catch_unwind(AssertUnwindSafe(|| {
        let handle = &*runtime;
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        let action = inner.superkey.handle_event(kind, timestamp_ms);
        MaitilsSuperKeyAction {
            kind: action.kind as u8,
            modifier_mask: action.modifier_mask,
            tap_key_code: action.tap_key_code,
        }
    }))
    .unwrap_or(MaitilsSuperKeyAction::PASS_THROUGH)
}

unsafe extern "C" fn core_superkey_reset_state(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let mut inner = (&*runtime).inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.superkey.reset_state();
    }));
}

unsafe extern "C" fn core_superkey_save_config(
    runtime: *mut MaitilsRuntime,
    config_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(config_json) else {
            return inner.operation_json(
                false,
                false,
                Some("Missing Super Key config JSON".to_string()),
                false,
                false,
            );
        };
        let parsed: SuperKeyConfig = match serde_json::from_str::<SuperKeyConfig>(&raw) {
            Ok(cfg) => cfg.sanitized(),
            Err(err) => {
                return inner.operation_json(
                    false,
                    false,
                    Some(format!("Invalid Super Key config JSON: {err}")),
                    false,
                    false,
                );
            }
        };
        let changed = inner.superkey.config() != &parsed;
        let flags = inner.superkey.update_config(parsed);
        let save_result = inner.persist_superkey();
        let reconf = flags.enabled_changed || flags.trigger_key_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, changed, error, changed && reconf, false)
    })
}

unsafe extern "C" fn core_superkey_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.superkey.reset_defaults();
        let save_result = inner.persist_superkey();
        let reconf = flags.enabled_changed || flags.trigger_key_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, true, error, reconf, false)
    })
}

static CORE_SUPERKEY_VTABLE: MaitilsCoreSuperKeyV1 = MaitilsCoreSuperKeyV1 {
    struct_size: size_of::<MaitilsCoreSuperKeyV1>() as u32,
    handle_key: Some(core_superkey_handle_key),
    reset_state: Some(core_superkey_reset_state),
    save_config_json: Some(core_superkey_save_config),
    reset_defaults: Some(core_superkey_reset_defaults),
};

/* -------------------------------------------------------------------------- */
/* Core Clipboard Vtable (`maitils.core.clipboard/1`)                         */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_clipboard_save_config(
    runtime: *mut MaitilsRuntime,
    config_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(config_json) else {
            return inner.operation_json(
                false,
                false,
                Some("Missing Clipboard config JSON".to_string()),
                false,
                false,
            );
        };
        let parsed: ClipboardConfig = match serde_json::from_str::<ClipboardConfig>(&raw) {
            Ok(cfg) => cfg.sanitized(),
            Err(err) => {
                return inner.operation_json(
                    false,
                    false,
                    Some(format!("Invalid Clipboard config JSON: {err}")),
                    false,
                    false,
                );
            }
        };
        let changed = inner.clipboard.config() != &parsed;
        let flags = inner.clipboard.update_config(parsed);
        let save_result = inner.persist_clipboard();
        let clip_reconf =
            flags.enabled_changed || flags.hotkeys_changed || flags.poll_interval_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, changed, error, false, changed && clip_reconf)
    })
}

unsafe extern "C" fn core_clipboard_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.clipboard.reset_defaults();
        let save_result = inner.persist_clipboard();
        let clip_reconf =
            flags.enabled_changed || flags.hotkeys_changed || flags.poll_interval_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, true, error, false, clip_reconf)
    })
}

unsafe extern "C" fn core_clipboard_record_text(
    runtime: *mut MaitilsRuntime,
    text: *const c_char,
    source_app: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let raw_text = read_optional_str(text).unwrap_or_default();
        let source = read_optional_str(source_app).filter(|s| !s.is_empty());
        let recorded = inner
            .clipboard
            .record_text(&raw_text, source.as_deref(), now_ms);
        to_json(&ClipboardRecordResult {
            recorded,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_record_files(
    runtime: *mut MaitilsRuntime,
    paths_json: *const c_char,
    source_app: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let paths: Vec<String> = read_optional_str(paths_json)
            .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
            .unwrap_or_default();
        let source = read_optional_str(source_app).filter(|s| !s.is_empty());
        let recorded = inner
            .clipboard
            .record_files(paths, source.as_deref(), now_ms);
        to_json(&ClipboardRecordResult {
            recorded,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_record_image(
    runtime: *mut MaitilsRuntime,
    bytes: *const u8,
    len: usize,
    mime: *const c_char,
    ext: *const c_char,
    source_app: *const c_char,
    now_ms: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let slice = if bytes.is_null() || len == 0 {
            &[]
        } else {
            slice::from_raw_parts(bytes, len)
        };
        let mime_str = read_optional_str(mime).unwrap_or_else(|| "image/png".to_string());
        let ext_str = read_optional_str(ext).unwrap_or_else(|| "png".to_string());
        let source = read_optional_str(source_app).filter(|s| !s.is_empty());
        let recorded =
            inner
                .clipboard
                .record_image_bytes(slice, &mime_str, &ext_str, source.as_deref(), now_ms);
        to_json(&ClipboardRecordResult {
            recorded,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_search(
    runtime: *mut MaitilsRuntime,
    query: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let q = read_optional_str(query).unwrap_or_default();
        let results: Vec<ClipboardEntryView> = inner.clipboard.search(&q);
        to_json(&results)
    })
}

unsafe extern "C" fn core_clipboard_fifo_next(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let action: ClipboardAction = inner.clipboard.dequeue_fifo_next();
        to_json(&action)
    })
}

unsafe extern "C" fn core_clipboard_clear_fifo(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        inner.clipboard.clear_fifo_queue();
        to_json(&inner.clipboard.status())
    })
}

unsafe extern "C" fn core_clipboard_move_entry(
    runtime: *mut MaitilsRuntime,
    source_id: u64,
    target_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let changed = inner.clipboard.move_entry(source_id, target_id);
        to_json(&ClipboardReorderResult {
            changed,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_set_custom_order(
    runtime: *mut MaitilsRuntime,
    ordered_ids_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let ids: Vec<u64> = read_optional_str(ordered_ids_json)
            .and_then(|raw| serde_json::from_str::<Vec<u64>>(&raw).ok())
            .unwrap_or_default();
        let changed = inner.clipboard.set_custom_order(&ids);
        to_json(&ClipboardReorderResult {
            changed,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_get_entry(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let action = inner.clipboard.get_entry_action(entry_id);
        to_json(&action)
    })
}

unsafe extern "C" fn core_clipboard_update_text(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
    text: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let new_text = read_optional_str(text).unwrap_or_default();
        let changed = inner.clipboard.update_entry_text(entry_id, &new_text);
        to_json(&ClipboardReorderResult {
            changed,
            status: inner.clipboard.status(),
        })
    })
}

unsafe extern "C" fn core_clipboard_toggle_pin(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let _ = inner.clipboard.toggle_pin(entry_id);
        to_json(&inner.clipboard.status())
    })
}

unsafe extern "C" fn core_clipboard_delete_entry(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let _ = inner.clipboard.delete_entry(entry_id);
        to_json(&inner.clipboard.status())
    })
}

unsafe extern "C" fn core_clipboard_clear_history(
    runtime: *mut MaitilsRuntime,
    keep_pinned: bool,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        inner.clipboard.clear_history(keep_pinned);
        to_json(&inner.clipboard.status())
    })
}

unsafe extern "C" fn core_clipboard_flush(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let mut inner = (&*runtime).inner.lock().unwrap_or_else(|e| e.into_inner());
        let _ = inner.clipboard.flush_if_dirty();
    }));
}

static CORE_CLIPBOARD_VTABLE: MaitilsCoreClipboardV1 = MaitilsCoreClipboardV1 {
    struct_size: size_of::<MaitilsCoreClipboardV1>() as u32,
    save_config_json: Some(core_clipboard_save_config),
    reset_defaults: Some(core_clipboard_reset_defaults),
    record_text: Some(core_clipboard_record_text),
    record_files_json: Some(core_clipboard_record_files),
    record_image: Some(core_clipboard_record_image),
    search_json: Some(core_clipboard_search),
    fifo_next_json: Some(core_clipboard_fifo_next),
    clear_fifo: Some(core_clipboard_clear_fifo),
    move_entry: Some(core_clipboard_move_entry),
    set_custom_order_json: Some(core_clipboard_set_custom_order),
    get_entry_json: Some(core_clipboard_get_entry),
    update_text: Some(core_clipboard_update_text),
    toggle_pin: Some(core_clipboard_toggle_pin),
    delete_entry: Some(core_clipboard_delete_entry),
    clear_history: Some(core_clipboard_clear_history),
    flush: Some(core_clipboard_flush),
};

/* -------------------------------------------------------------------------- */
/* Core Automation Vtable (`maitils.core.automation/1`)                       */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_automation_evaluate(
    config_json: *const c_char,
    event_json: *const c_char,
    context_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(|| {
        let cfg_raw = read_optional_str(config_json).unwrap_or_default();
        let ev_raw = read_optional_str(event_json).unwrap_or_default();
        let ctx_raw = read_optional_str(context_json).unwrap_or_default();
        let cfg: maitils_core::automation::AutomationConfig =
            match serde_json::from_str(&cfg_raw) {
                Ok(parsed) => parsed,
                Err(_) => return "[]".to_string(),
            };
        let ev: maitils_core::automation::AutomationEvent = match serde_json::from_str(&ev_raw) {
            Ok(parsed) => parsed,
            Err(_) => return "[]".to_string(),
        };
        let ctx: maitils_core::automation::AutomationContext =
            serde_json::from_str(&ctx_raw).unwrap_or_default();
        let plans = maitils_core::automation::evaluate_event(&cfg.sanitized(), &ev, &ctx);
        to_json(&plans)
    })
    .unwrap_or_else(|_| "[]".to_string());
    into_c_string(result)
}

unsafe extern "C" fn core_automation_validate_expr(
    expr: *const c_char,
    condition_count: u32,
) -> *mut c_char {
    let result = catch_unwind(|| {
        let raw = read_optional_str(expr).unwrap_or_default();
        match maitils_core::automation::validate_condition_expr(&raw, condition_count as usize) {
            Ok(()) => String::new(),
            Err(err) => err,
        }
    })
    .unwrap_or_else(|_| "Invalid expression".to_string());
    into_c_string(result)
}

unsafe extern "C" fn core_automation_migrate_legacy(config_dir: *const c_char) -> *mut c_char {
    let result = catch_unwind(|| {
        let Some(dir) = read_optional_str(config_dir) else {
            return String::new();
        };
        match maitils_core::automation::migrate_legacy_automation_toml(PathBuf::from(&dir).as_path())
        {
            Some(cfg) => to_json(&cfg),
            None => String::new(),
        }
    })
    .unwrap_or_default();
    into_c_string(result)
}

static CORE_AUTOMATION_VTABLE: MaitilsCoreAutomationV1 = MaitilsCoreAutomationV1 {
    struct_size: size_of::<MaitilsCoreAutomationV1>() as u32,
    evaluate_json: Some(core_automation_evaluate),
    validate_expr: Some(core_automation_validate_expr),
    migrate_legacy_json: Some(core_automation_migrate_legacy),
};

/* -------------------------------------------------------------------------- */
/* Core Workspace Vtable (`maitils.core.workspace/1`)                         */
/* -------------------------------------------------------------------------- */

unsafe extern "C" fn core_workspace_sanitize_id(raw: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    struct SanitizeResult {
        id: Option<String>,
    }

    let result = catch_unwind(|| {
        let input = read_optional_str(raw).unwrap_or_default();
        SanitizeResult {
            id: sanitize_profile_id(&input),
        }
    })
    .unwrap_or(SanitizeResult { id: None });
    into_c_string(to_json(&result))
}

unsafe extern "C" fn core_workspace_parse_toml(
    toml_text: *const c_char,
    fallback_id: *const c_char,
) -> *mut c_char {
    #[derive(Serialize)]
    struct ParseResult {
        ok: bool,
        profile: Option<WorkspaceProfile>,
        error: Option<String>,
    }

    let result = catch_unwind(|| {
        let Some(raw) = read_optional_str(toml_text) else {
            return ParseResult {
                ok: false,
                profile: None,
                error: Some("Missing TOML input".into()),
            };
        };
        let fallback_raw = read_optional_str(fallback_id).unwrap_or_default();
        let fallback = sanitize_profile_id(&fallback_raw).unwrap_or_default();
        match WorkspaceProfile::from_toml_str(&raw) {
            Ok(mut profile) => {
                if profile.id.trim().is_empty() {
                    profile.id = fallback.clone();
                }
                if profile.name.trim().is_empty() {
                    profile.name = if !profile.id.is_empty() {
                        profile.id.clone()
                    } else {
                        fallback
                    };
                }
                ParseResult {
                    ok: true,
                    profile: Some(profile),
                    error: None,
                }
            }
            Err(err) => ParseResult {
                ok: false,
                profile: None,
                error: Some(err.to_string()),
            },
        }
    })
    .unwrap_or_else(|_| ParseResult {
        ok: false,
        profile: None,
        error: Some("Panic while parsing workspace TOML".into()),
    });
    into_c_string(to_json(&result))
}

unsafe extern "C" fn core_workspace_serialize_toml(profile_json: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    struct SerializeResult {
        ok: bool,
        toml: Option<String>,
        error: Option<String>,
    }

    let result = catch_unwind(|| {
        let Some(raw) = read_optional_str(profile_json) else {
            return SerializeResult {
                ok: false,
                toml: None,
                error: Some("Missing workspace profile JSON".into()),
            };
        };
        let mut profile: WorkspaceProfile = match serde_json::from_str(&raw) {
            Ok(parsed) => parsed,
            Err(err) => {
                return SerializeResult {
                    ok: false,
                    toml: None,
                    error: Some(format!("Invalid workspace JSON: {err}")),
                };
            }
        };
        profile.id = sanitize_profile_id(&profile.id).unwrap_or_default();
        if profile.id.is_empty() {
            return SerializeResult {
                ok: false,
                toml: None,
                error: Some("Invalid workspace profile ID".into()),
            };
        }
        profile.dock_profile = sanitize_profile_id(&profile.dock_profile).unwrap_or_default();
        profile.environment = profile.environment.sanitized();
        match profile.to_toml_string() {
            Ok(toml) => SerializeResult {
                ok: true,
                toml: Some(toml),
                error: None,
            },
            Err(err) => SerializeResult {
                ok: false,
                toml: None,
                error: Some(err.to_string()),
            },
        }
    })
    .unwrap_or_else(|_| SerializeResult {
        ok: false,
        toml: None,
        error: Some("Panic while serializing workspace TOML".into()),
    });
    into_c_string(to_json(&result))
}

static CORE_WORKSPACE_VTABLE: MaitilsCoreWorkspaceV1 = MaitilsCoreWorkspaceV1 {
    struct_size: size_of::<MaitilsCoreWorkspaceV1>() as u32,
    sanitize_id: Some(core_workspace_sanitize_id),
    parse_toml_json: Some(core_workspace_parse_toml),
    serialize_toml_json: Some(core_workspace_serialize_toml),
};

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    unsafe fn take_string(ptr: *mut c_char) -> String {
        assert!(!ptr.is_null());
        let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
        maitils_string_free(ptr);
        text
    }

    #[test]
    fn queries_all_core_extensions_and_rejects_unknown() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ffi-ext-{}-{nanos}", std::process::id()));
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let runtime = maitils_runtime_new(c_dir.as_ptr());
        assert!(!runtime.is_null());

        for (cap, min_size) in [
            (CAP_CORE_BUS_V1, size_of::<MaitilsCoreBusV1>()),
            (CAP_CORE_PLUGINS_V1, size_of::<MaitilsCorePluginsV1>()),
            (CAP_CORE_CONFIG_V1, size_of::<MaitilsCoreConfigV1>()),
            (CAP_CORE_SUPERKEY_V1, size_of::<MaitilsCoreSuperKeyV1>()),
            (CAP_CORE_CLIPBOARD_V1, size_of::<MaitilsCoreClipboardV1>()),
            (CAP_CORE_AUTOMATION_V1, size_of::<MaitilsCoreAutomationV1>()),
            (CAP_CORE_WORKSPACE_V1, size_of::<MaitilsCoreWorkspaceV1>()),
        ] {
            let c_cap = CString::new(cap).unwrap();
            let ptr = maitils_runtime_get_extension(runtime, c_cap.as_ptr());
            assert!(!ptr.is_null(), "missing extension {cap}");
            let struct_size = unsafe { *(ptr as *const u32) } as usize;
            assert!(struct_size >= min_size, "bad struct_size for {cap}");
        }

        let unknown = CString::new("maitils.core.nonexistent/99").unwrap();
        assert!(maitils_runtime_get_extension(runtime, unknown.as_ptr()).is_null());

        maitils_runtime_free(runtime);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn exercises_clipboard_and_bus_through_query_interface_vtables() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ffi-{}-{nanos}", std::process::id()));
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).expect("cstring");

        let runtime = maitils_runtime_new(c_dir.as_ptr());
        assert!(!runtime.is_null());

        unsafe {
            let clip_cap = CString::new(CAP_CORE_CLIPBOARD_V1).unwrap();
            let clip = &*(maitils_runtime_get_extension(runtime, clip_cap.as_ptr())
                as *const MaitilsCoreClipboardV1);
            let cfg_cap = CString::new(CAP_CORE_CONFIG_V1).unwrap();
            let cfg = &*(maitils_runtime_get_extension(runtime, cfg_cap.as_ptr())
                as *const MaitilsCoreConfigV1);
            let bus_cap = CString::new(CAP_CORE_BUS_V1).unwrap();
            let bus = &*(maitils_runtime_get_extension(runtime, bus_cap.as_ptr())
                as *const MaitilsCoreBusV1);

            let first = CString::new("alpha").unwrap();
            let second = CString::new("beta").unwrap();
            let _ = take_string((clip.record_text.unwrap())(runtime, first.as_ptr(), ptr::null(), 1));
            let _ = take_string((clip.record_text.unwrap())(runtime, second.as_ptr(), ptr::null(), 2));

            let empty_query = CString::new("").unwrap();
            let listed = take_string((clip.search_json.unwrap())(runtime, empty_query.as_ptr()));
            let entries: Vec<serde_json::Value> = serde_json::from_str(&listed).unwrap();
            let alpha_id = entries
                .iter()
                .find(|e| e["preview"] == "alpha")
                .unwrap()["id"]
                .as_u64()
                .unwrap();
            let updated_text = CString::new("ALPHA").unwrap();
            let update_json =
                take_string((clip.update_text.unwrap())(runtime, alpha_id, updated_text.as_ptr()));
            assert!(update_json.contains("\"changed\":true"));

            let paste1 = take_string((clip.fifo_next_json.unwrap())(runtime));
            assert!(paste1.contains("\"ALPHA\""));
            let paste2 = take_string((clip.fifo_next_json.unwrap())(runtime));
            assert!(paste2.contains("\"beta\""));
            let empty = take_string((clip.fifo_next_json.unwrap())(runtime));
            assert!(empty.contains("\"kind\":\"empty\""));

            let query = CString::new("fifo").unwrap();
            let search_json = take_string((cfg.search_modules_json.unwrap())(runtime, query.as_ptr()));
            assert!(search_json.contains("Clipboard"));

            // Bus advertise/discover smoke test via QueryInterface vtable.
            let ct = CString::new("kuranne/automation.action/1").unwrap();
            let id = CString::new("demo/p.ping").unwrap();
            let desc = b"{\"label\":\"Ping\"}";
            assert!((bus.advertise_contract.unwrap())(
                runtime,
                ct.as_ptr(),
                id.as_ptr(),
                MaitilsByteSlice::from_bytes(desc)
            ));
            let mut count = 0usize;
            unsafe extern "C" fn count_cb(
                _: *const c_char,
                _: *const c_char,
                _: *const c_char,
                _: MaitilsByteSlice,
                ud: *mut c_void,
            ) {
                *(ud as *mut usize) += 1;
            }
            (bus.discover_contracts.unwrap())(
                runtime,
                ct.as_ptr(),
                Some(count_cb),
                &mut count as *mut usize as *mut c_void,
            );
            assert_eq!(count, 1);

            // Re-entrant bus topology callback calling `core_config_snapshot` must not deadlock (C-03).
            struct ReentrantCtx {
                rt: *mut MaitilsRuntime,
                cfg: *const MaitilsCoreConfigV1,
                entered: bool,
            }
            unsafe extern "C" fn reenter_cb(ud: *mut c_void) {
                let rctx = &mut *(ud as *mut ReentrantCtx);
                let snap = take_string(((*rctx.cfg).get_state_json.unwrap())(rctx.rt));
                assert!(snap.contains("plugin_api_version"));
                rctx.entered = true;
            }
            let mut rctx = ReentrantCtx {
                rt: runtime,
                cfg: cfg as *const MaitilsCoreConfigV1,
                entered: false,
            };
            let watch_id = (bus.watch_topology.unwrap())(
                runtime,
                Some(reenter_cb),
                &mut rctx as *mut ReentrantCtx as *mut c_void,
            );
            let id2 = CString::new("demo/p.pong").unwrap();
            assert!((bus.advertise_contract.unwrap())(
                runtime,
                ct.as_ptr(),
                id2.as_ptr(),
                MaitilsByteSlice::from_bytes(desc)
            ));
            assert!(rctx.entered);
            (bus.unwatch_topology.unwrap())(runtime, watch_id);

            // UI capability registration via additive plugins vtable field (M-04).
            let plugins_cap = CString::new(CAP_CORE_PLUGINS_V1).unwrap();
            let plugins = &*(maitils_runtime_get_extension(runtime, plugins_cap.as_ptr())
                as *const MaitilsCorePluginsV1);
            let kinds = CString::new(r#"["maitils.ui.toggle/1","maitils.ui.section/1"]"#).unwrap();
            assert!((plugins.set_supported_ui_kinds_json.unwrap())(runtime, kinds.as_ptr()));
            let invalid = CString::new("not-json").unwrap();
            assert!(!(plugins.set_supported_ui_kinds_json.unwrap())(runtime, invalid.as_ptr()));
        }

        maitils_runtime_free(runtime);
        let _ = fs::remove_dir_all(dir);
    }
}
