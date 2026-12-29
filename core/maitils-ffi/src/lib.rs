//! C ABI bridge exposing `maitils-core` to native macOS (Swift) and Windows (C# .NET) shells.

use std::collections::BTreeMap;
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::slice;
use std::sync::Mutex;

use maitils_core::clipboard::{
    ClipboardAction, ClipboardConfig, ClipboardEngine, ClipboardEntryView, ClipboardStatus,
    HotkeyBinding,
};
use maitils_core::config::{
    default_config_directory, default_data_directory, plugins_directory, ConfigStore,
    GeneralConfig, MuactlnConfig,
};
use maitils_core::modules::{builtin_descriptors, ModuleDescriptor};
use maitils_core::muactln::{parse_media_event, MuactlnDecision, MuactlnEngine, MuactlnStatus};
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
    /// Action discriminant matching `SuperKeyActionKind`.
    pub kind: u8,
    /// Modifier bitmask (`CTRL=1, ALT=2, CMD=4, SHIFT=8`).
    pub modifier_mask: u8,
    /// Virtual key code to emit when `kind == EmitTapKey`.
    pub tap_key_code: u16,
}

impl MaitilsSuperKeyAction {
    /// Default pass-through action returned on null pointers or invalid event kinds.
    const PASS_THROUGH: Self = Self {
        kind: SuperKeyActionKind::PassThrough as u8,
        modifier_mask: 0,
        tap_key_code: 0,
    };
}

/// Inner mutable runtime state protected by a mutex for thread-safe FFI calls.
struct RuntimeInner {
    store: ConfigStore,
    muactln: MuactlnEngine,
    superkey: SuperKeyEngine,
    clipboard: ClipboardEngine,
    plugins: PluginManager,
    plugin_loader: NativePluginLoader,
    crash_guard: PluginCrashGuard,
}

/// Opaque handle exported across the C ABI.
pub struct MaitilsRuntime {
    inner: Mutex<RuntimeInner>,
}

/// Full runtime snapshot serialized as JSON for native UI synchronization.
#[derive(Serialize)]
struct RuntimeStateSnapshot {
    config_dir: String,
    general_config_path: String,
    muactln_config_path: String,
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
    muactln_config: MuactlnConfig,
    muactln_status: MuactlnStatus,
    superkey_config: SuperKeyConfig,
    superkey_status: SuperKeyStatus,
    clipboard_config: ClipboardConfig,
    clipboard_status: ClipboardStatus,
}

/// Result envelope returned by mutating and reload FFI operations.
#[derive(Serialize)]
struct OperationResult {
    ok: bool,
    changed: bool,
    error: Option<String>,
    adapter_restart_needed: bool,
    superkey_reconfigure_needed: bool,
    clipboard_reconfigure_needed: bool,
    browser_lookup_bundle_id: Option<String>,
    decision: Option<MuactlnDecision>,
    state: RuntimeStateSnapshot,
}

/// Result envelope indicating whether the shell must inspect a browser tab URL.
#[derive(Serialize)]
struct BrowserLookupResult {
    browser_bundle_id: Option<String>,
}

/// Result envelope returned by clipboard recording operations.
#[derive(Serialize)]
struct ClipboardRecordResult {
    recorded: bool,
    status: ClipboardStatus,
}

/// Result envelope returned by plugin install/uninstall operations.
#[derive(Serialize)]
struct PluginOperationResult {
    ok: bool,
    error: Option<String>,
    installed: Option<InstalledPluginInfo>,
    removed: bool,
}

impl RuntimeInner {
    /// Builds a JSON snapshot of the per-module config store and all module engines.
    fn snapshot(&self) -> RuntimeStateSnapshot {
        RuntimeStateSnapshot {
            config_dir: self.store.config_dir().to_string_lossy().into_owned(),
            general_config_path: self.store.general_path().to_string_lossy().into_owned(),
            muactln_config_path: self.store.muactln_path().to_string_lossy().into_owned(),
            superkey_config_path: self.store.superkey_path().to_string_lossy().into_owned(),
            clipboard_config_path: self.store.clipboard_path().to_string_lossy().into_owned(),
            plugins_dir: self.plugins.plugins_dir().to_string_lossy().into_owned(),
            plugin_registry_url: self.store.general().plugin_registry_url.clone(),
            plugin_registry_urls: self.store.general().effective_registry_urls(),
            plugin_toggle_hotkeys: self.store.general().plugin_toggle_hotkeys.clone(),
            keep_dock_icon_when_closed: self.store.general().keep_dock_icon_when_closed,
            plugin_api_version: PLUGIN_API_VERSION,
            last_config_error: self.store.last_error().map(String::from),
            last_saved_unix_ms: self.store.last_saved_unix_ms(),
            descriptors: builtin_descriptors(),
            muactln_config: self.muactln.config().clone(),
            muactln_status: self.muactln.status(),
            superkey_config: self.superkey.config().clone(),
            superkey_status: self.superkey.status(),
            clipboard_config: self.clipboard.config().clone(),
            clipboard_status: self.clipboard.status(),
        }
    }

    /// Saves the engine's current `MuactlnConfig` back to `modules/muactln.toml`.
    fn persist_muactln(&mut self) -> Result<(), String> {
        let next = self.muactln.config().clone();
        self.store.save_muactln(next)
    }

    /// Saves the engine's current `SuperKeyConfig` back to `modules/superkey.toml`.
    fn persist_superkey(&mut self) -> Result<(), String> {
        let next = self.superkey.config().clone();
        self.store.save_superkey(next)
    }

    /// Saves the engine's current `ClipboardConfig` back to `modules/clipboard.toml`.
    fn persist_clipboard(&mut self) -> Result<(), String> {
        let next = self.clipboard.config().clone();
        self.store.save_clipboard(next)
    }

    /// Builds a generic `OperationResult` JSON envelope.
    fn operation_json(
        &self,
        ok: bool,
        changed: bool,
        error: Option<String>,
        adapter_restart_needed: bool,
        superkey_reconfigure_needed: bool,
        clipboard_reconfigure_needed: bool,
        browser_lookup_bundle_id: Option<String>,
        decision: Option<MuactlnDecision>,
    ) -> String {
        to_json(&OperationResult {
            ok,
            changed,
            error,
            adapter_restart_needed,
            superkey_reconfigure_needed,
            clipboard_reconfigure_needed,
            browser_lookup_bundle_id,
            decision,
            state: self.snapshot(),
        })
    }

    /// Evaluates immediate runtime side effects after a `Muactln` configuration mutation.
    fn evaluate_after_muactln_change(
        &mut self,
        changed: bool,
        save_result: Result<(), String>,
        adapter_changed: bool,
    ) -> String {
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };

        let (browser_lookup_bundle_id, decision) = if changed {
            if let Some(browser_id) = self.muactln.needs_browser_tab_lookup_for_last_event() {
                (Some(browser_id), None)
            } else {
                (None, Some(self.muactln.reevaluate_current_state(None)))
            }
        } else {
            (None, None)
        };

        self.operation_json(
            ok,
            changed,
            error,
            changed && adapter_changed,
            false,
            false,
            browser_lookup_bundle_id,
            decision,
        )
    }
}

/// Creates a new `MaitilsRuntime` rooted at `config_dir` (or the default XDG directory when NULL).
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
                // Isolate data files alongside custom config directories so tests stay self-contained.
                let isolated_data = resolved.join(".data");
                (resolved, isolated_data)
            }
            None => (default_config_directory(), default_data_directory()),
        };

        let store = ConfigStore::open(dir);
        let muactln = MuactlnEngine::new(store.muactln().clone());
        let superkey = SuperKeyEngine::new(store.superkey().clone());
        let plugins_dir = plugins_directory(&data_dir);
        let plugins = PluginManager::new(plugins_dir.clone());
        let (crash_guard, _) = PluginCrashGuard::open(plugins_dir);
        let clipboard = ClipboardEngine::new(store.clipboard().clone(), data_dir);
        Box::into_raw(Box::new(MaitilsRuntime {
            inner: Mutex::new(RuntimeInner {
                store,
                muactln,
                superkey,
                clipboard,
                plugins,
                plugin_loader: NativePluginLoader::new(),
                crash_guard,
            }),
        }))
    });

    result.unwrap_or(ptr::null_mut())
}

/// Frees a `MaitilsRuntime` previously created by `maitils_runtime_new`, flushing clipboard history.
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
        drop(boxed);
    });
}

/// Frees a UTF-8 C string returned by any `maitils_*` function.
#[no_mangle]
pub extern "C" fn maitils_string_free(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(|| unsafe {
        drop(CString::from_raw(ptr));
    });
}

/// Returns a JSON snapshot of the runtime state.
#[no_mangle]
pub extern "C" fn maitils_get_state_json(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| to_json(&inner.snapshot()))
}

/// Reloads all per-module TOML files from disk and returns immediate side effects.
#[no_mangle]
pub extern "C" fn maitils_reload_config(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| match inner.store.reload_all() {
        Ok(changed) => {
            if !changed {
                return inner.operation_json(true, false, None, false, false, false, None, None);
            }
            let muactln_changed = inner.muactln.config() != inner.store.muactln();
            let muactln_flags = if muactln_changed {
                let loaded = inner.store.muactln().clone();
                inner.muactln.update_config(loaded)
            } else {
                maitils_core::muactln::ConfigChangeFlags {
                    enabled_changed: false,
                    adapter_changed: false,
                }
            };

            let sk_loaded = inner.store.superkey().clone();
            let sk_flags = inner.superkey.update_config(sk_loaded);
            let sk_reconf = sk_flags.enabled_changed || sk_flags.trigger_key_changed;

            let clip_loaded = inner.store.clipboard().clone();
            let clip_flags = inner.clipboard.update_config(clip_loaded);
            let clip_reconf = clip_flags.enabled_changed
                || clip_flags.hotkeys_changed
                || clip_flags.poll_interval_changed;

            let (browser_lookup_bundle_id, decision) = if muactln_changed {
                if let Some(browser_id) = inner.muactln.needs_browser_tab_lookup_for_last_event() {
                    (Some(browser_id), None)
                } else {
                    (None, Some(inner.muactln.reevaluate_current_state(None)))
                }
            } else {
                (None, None)
            };

            inner.operation_json(
                true,
                true,
                None,
                muactln_flags.adapter_changed,
                sk_reconf,
                clip_reconf,
                browser_lookup_bundle_id,
                decision,
            )
        }
        Err(message) => {
            inner.operation_json(false, false, Some(message), false, false, false, None, None)
        }
    })
}

/// Parses a `MuactlnConfig` JSON object, updates the engine, persists `modules/muactln.toml`,
/// and returns an immediate re-evaluation decision.
#[no_mangle]
pub extern "C" fn maitils_save_muactln_config_json(
    runtime: *mut MaitilsRuntime,
    config_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(config_json) else {
            return inner.evaluate_after_muactln_change(
                false,
                Err("Missing config JSON".to_string()),
                false,
            );
        };
        let parsed: MuactlnConfig = match serde_json::from_str::<MuactlnConfig>(&raw) {
            Ok(cfg) => cfg.sanitized(),
            Err(err) => {
                return inner.evaluate_after_muactln_change(
                    false,
                    Err(format!("Invalid Muactln config JSON: {err}")),
                    false,
                );
            }
        };
        let changed = inner.muactln.config() != &parsed;
        let flags = inner.muactln.update_config(parsed);
        let save_result = inner.persist_muactln();
        inner.evaluate_after_muactln_change(changed, save_result, flags.adapter_changed)
    })
}

/// Adds an app whitelist entry, saves `modules/muactln.toml`, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_add_app(
    runtime: *mut MaitilsRuntime,
    entry: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let raw = read_optional_str(entry).unwrap_or_default();
        let changed = inner.muactln.add_app(&raw);
        let save_result = if changed {
            inner.persist_muactln()
        } else {
            Ok(())
        };
        inner.evaluate_after_muactln_change(changed, save_result, false)
    })
}

/// Removes an app whitelist entry, saves `modules/muactln.toml`, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_remove_app(
    runtime: *mut MaitilsRuntime,
    entry: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let raw = read_optional_str(entry).unwrap_or_default();
        let changed = inner.muactln.remove_app(&raw);
        let save_result = if changed {
            inner.persist_muactln()
        } else {
            Ok(())
        };
        inner.evaluate_after_muactln_change(changed, save_result, false)
    })
}

/// Normalizes and adds a website whitelist entry, saves `modules/muactln.toml`, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_add_website(
    runtime: *mut MaitilsRuntime,
    entry: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let raw = read_optional_str(entry).unwrap_or_default();
        let changed = inner.muactln.add_website(&raw);
        let save_result = if changed {
            inner.persist_muactln()
        } else {
            Ok(())
        };
        inner.evaluate_after_muactln_change(changed, save_result, false)
    })
}

/// Removes a website whitelist entry, saves `modules/muactln.toml`, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_remove_website(
    runtime: *mut MaitilsRuntime,
    entry: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let raw = read_optional_str(entry).unwrap_or_default();
        let changed = inner.muactln.remove_website(&raw);
        let save_result = if changed {
            inner.persist_muactln()
        } else {
            Ok(())
        };
        inner.evaluate_after_muactln_change(changed, save_result, false)
    })
}

/// Resets `Muactln` settings to defaults (preserving `enabled`), saves TOML, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.muactln.reset_defaults();
        let save_result = inner.persist_muactln();
        inner.evaluate_after_muactln_change(true, save_result, flags.adapter_changed)
    })
}

/// Prepares an immediate manual trigger decision for GUI test buttons.
#[no_mangle]
pub extern "C" fn maitils_muactln_prepare_manual_trigger(
    runtime: *mut MaitilsRuntime,
    is_play: bool,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let decision = inner.muactln.prepare_manual_trigger(is_play);
        to_json(&decision)
    })
}

/// Reports whether the native shell should query a browser's active tab URL for this media event.
#[no_mangle]
pub extern "C" fn maitils_muactln_check_browser_lookup(
    runtime: *mut MaitilsRuntime,
    raw_media_json: *const c_char,
    localized_names_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(raw_media_json) else {
            return to_json(&BrowserLookupResult {
                browser_bundle_id: None,
            });
        };
        let Some(event) = parse_media_event(&raw) else {
            return to_json(&BrowserLookupResult {
                browser_bundle_id: None,
            });
        };
        let names = parse_localized_names(localized_names_json);
        let browser_bundle_id = inner.muactln.needs_browser_tab_lookup(&event, &names);
        to_json(&BrowserLookupResult { browser_bundle_id })
    })
}

/// Evaluates one media event line and returns a JSON `MuactlnDecision`.
#[no_mangle]
pub extern "C" fn maitils_muactln_process_media_line(
    runtime: *mut MaitilsRuntime,
    raw_media_json: *const c_char,
    localized_names_json: *const c_char,
    browser_tab_url: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(raw) = read_optional_str(raw_media_json) else {
            return to_json(&MuactlnDecision::NoOp);
        };
        let Some(event) = parse_media_event(&raw) else {
            return to_json(&MuactlnDecision::NoOp);
        };
        let names = parse_localized_names(localized_names_json);
        let tab_url = read_optional_str(browser_tab_url);
        let decision = inner
            .muactln
            .evaluate_event(&event, &names, tab_url.as_deref());
        to_json(&decision)
    })
}

/// Re-evaluates the cached media event immediately with a freshly queried browser tab URL.
#[no_mangle]
pub extern "C" fn maitils_muactln_reevaluate_with_browser_tab(
    runtime: *mut MaitilsRuntime,
    browser_tab_url: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let tab_url = read_optional_str(browser_tab_url);
        let decision = inner.muactln.reevaluate_current_state(tab_url.as_deref());
        to_json(&decision)
    })
}

/// Records the outcome of opening (or skipping) a trigger link in the native OS shell.
#[no_mangle]
pub extern "C" fn maitils_muactln_record_trigger_outcome(
    runtime: *mut MaitilsRuntime,
    url: *const c_char,
    label: *const c_char,
    error_message: *const c_char,
    skipped_not_running: bool,
) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let Ok(mut inner) = handle.inner.lock() else {
            return;
        };
        let url_str = read_optional_str(url).unwrap_or_default();
        let label_str = read_optional_str(label).unwrap_or_default();
        let error_str = read_optional_str(error_message);
        inner.muactln.record_trigger_outcome(
            &url_str,
            &label_str,
            error_str.as_deref(),
            skipped_not_running,
        );
    }));
}

/// Handles one Super Key event synchronously with zero heap allocation.
#[no_mangle]
pub extern "C" fn maitils_superkey_handle_key(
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
    let result = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        let action = inner.superkey.handle_event(kind, timestamp_ms);
        MaitilsSuperKeyAction {
            kind: action.kind as u8,
            modifier_mask: action.modifier_mask,
            tap_key_code: action.tap_key_code,
        }
    }));
    result.unwrap_or(MaitilsSuperKeyAction::PASS_THROUGH)
}

/// Resets any stuck Super Key press/chord state back to Idle.
#[no_mangle]
pub extern "C" fn maitils_superkey_reset_state(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.superkey.reset_state();
    }));
}

/// Parses a `SuperKeyConfig` JSON object, updates the engine, and persists `modules/superkey.toml`.
#[no_mangle]
pub extern "C" fn maitils_save_superkey_config_json(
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
                false,
                None,
                None,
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
                    false,
                    None,
                    None,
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
        inner.operation_json(ok, changed, error, false, changed && reconf, false, None, None)
    })
}

/// Resets `Super Key` settings to defaults (preserving `enabled`) and saves `modules/superkey.toml`.
#[no_mangle]
pub extern "C" fn maitils_superkey_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.superkey.reset_defaults();
        let save_result = inner.persist_superkey();
        let reconf = flags.enabled_changed || flags.trigger_key_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, true, error, false, reconf, false, None, None)
    })
}

/// Parses a `ClipboardConfig` JSON object, updates the engine, and persists `modules/clipboard.toml`.
#[no_mangle]
pub extern "C" fn maitils_save_clipboard_config_json(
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
                false,
                None,
                None,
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
                    false,
                    None,
                    None,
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
        inner.operation_json(
            ok,
            changed,
            error,
            false,
            false,
            changed && clip_reconf,
            None,
            None,
        )
    })
}

/// Resets `Clipboard` settings to defaults (preserving `enabled`) and saves `modules/clipboard.toml`.
#[no_mangle]
pub extern "C" fn maitils_clipboard_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.clipboard.reset_defaults();
        let save_result = inner.persist_clipboard();
        let clip_reconf =
            flags.enabled_changed || flags.hotkeys_changed || flags.poll_interval_changed;
        let (ok, error) = match save_result {
            Ok(()) => (true, None),
            Err(message) => (false, Some(message)),
        };
        inner.operation_json(ok, true, error, false, false, clip_reconf, None, None)
    })
}

/// Records plain text into clipboard history and the Always-on FIFO queue.
#[no_mangle]
pub extern "C" fn maitils_clipboard_record_text(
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

/// Records zero-copy file URL references from a JSON array of absolute path strings.
#[no_mangle]
pub extern "C" fn maitils_clipboard_record_files_json(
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

/// Records capped image bytes into `blobs/` when enabled and within `max_image_bytes`.
#[no_mangle]
pub extern "C" fn maitils_clipboard_record_image(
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
            unsafe { slice::from_raw_parts(bytes, len) }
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

/// Searches clipboard history and returns a JSON array of `ClipboardEntryView`.
#[no_mangle]
pub extern "C" fn maitils_clipboard_search_json(
    runtime: *mut MaitilsRuntime,
    query: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let q = read_optional_str(query).unwrap_or_default();
        let results: Vec<ClipboardEntryView> = inner.clipboard.search(&q);
        to_json(&results)
    })
}

/// Pops and returns the oldest queued unpasted item as a JSON `ClipboardAction`.
#[no_mangle]
pub extern "C" fn maitils_clipboard_fifo_next_json(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let action: ClipboardAction = inner.clipboard.dequeue_fifo_next();
        to_json(&action)
    })
}

/// Result returned by clipboard reordering calls.
#[derive(Serialize)]
struct ClipboardReorderResult {
    changed: bool,
    status: ClipboardStatus,
}

/// Clears the pending Always-on FIFO queue without deleting clipboard history.
#[no_mangle]
pub extern "C" fn maitils_clipboard_clear_fifo(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        inner.clipboard.clear_fifo_queue();
        to_json(&inner.clipboard.status())
    })
}

/// Moves `source_id` to `target_id`'s slot in both history order and sequential paste queue.
#[no_mangle]
pub extern "C" fn maitils_clipboard_move_entry(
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

/// Promotes `ordered_ids_json` (JSON array of entry IDs) to `#1, #2, ...` in queue and top of history.
#[no_mangle]
pub extern "C" fn maitils_clipboard_set_custom_order_json(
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

/// Looks up a single clipboard history entry by ID for paste restoration.
#[no_mangle]
pub extern "C" fn maitils_clipboard_get_entry_json(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let action = inner.clipboard.get_entry_action(entry_id);
        to_json(&action)
    })
}

/// Updates the text content of an existing clipboard text entry in place while preserving its ID,
/// pin state, history slot, and FIFO/LIFO queue order.
#[no_mangle]
pub extern "C" fn maitils_clipboard_update_text(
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

/// Toggles pin state for `entry_id` and returns updated `ClipboardStatus` JSON.
#[no_mangle]
pub extern "C" fn maitils_clipboard_toggle_pin(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let _ = inner.clipboard.toggle_pin(entry_id);
        to_json(&inner.clipboard.status())
    })
}

/// Deletes `entry_id` from history and FIFO queue and returns updated `ClipboardStatus` JSON.
#[no_mangle]
pub extern "C" fn maitils_clipboard_delete_entry(
    runtime: *mut MaitilsRuntime,
    entry_id: u64,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let _ = inner.clipboard.delete_entry(entry_id);
        to_json(&inner.clipboard.status())
    })
}

/// Clears clipboard history (keeping pinned items when `keep_pinned` is true).
#[no_mangle]
pub extern "C" fn maitils_clipboard_clear_history(
    runtime: *mut MaitilsRuntime,
    keep_pinned: bool,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        inner.clipboard.clear_history(keep_pinned);
        to_json(&inner.clipboard.status())
    })
}

/// Flushes dirty clipboard history to disk when persistence is enabled.
#[no_mangle]
pub extern "C" fn maitils_clipboard_flush(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        let _ = inner.clipboard.flush_if_dirty();
    }));
}

/// Returns a JSON array of built-in module descriptors matching `query`.
#[no_mangle]
pub extern "C" fn maitils_search_modules_json(
    _runtime: *mut MaitilsRuntime,
    query: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(|| {
        let raw_query = read_optional_str(query).unwrap_or_default();
        let matches: Vec<ModuleDescriptor> = builtin_descriptors()
            .into_iter()
            .filter(|desc| desc.matches(&raw_query))
            .collect();
        into_c_string(to_json(&matches))
    });
    result.unwrap_or(ptr::null_mut())
}

/// Returns a JSON array of installed `.maitilsplugin` bundles discovered on disk.
#[no_mangle]
pub extern "C" fn maitils_plugins_list_installed_json(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| to_json(&inner.plugins.list_installed()))
}

/// Verifies SHA-256, safely extracts, and installs a `.tar.gz` plugin archive.
#[no_mangle]
pub extern "C" fn maitils_plugins_install_archive_json(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    archive_path: *const c_char,
    expected_sha256: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing plugin_id".to_string()),
                installed: None,
                removed: false,
            });
        };
        let Some(archive) = read_optional_str(archive_path) else {
            return to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing archive_path".to_string()),
                installed: None,
                removed: false,
            });
        };
        let sha = read_optional_str(expected_sha256).unwrap_or_default();
        match inner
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
        }
    })
}

/// Result envelope returned by `maitils_plugin_load_json` / `maitils_plugin_unload_json`.
#[derive(Serialize)]
struct NativePluginCallResult {
    ok: bool,
    error: Option<String>,
    payload: Option<String>,
}

/// Uninstalls `<plugin_id>.maitilsplugin` from disk without deleting user config TOML files.
#[no_mangle]
pub extern "C" fn maitils_plugins_uninstall_json(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&PluginOperationResult {
                ok: false,
                error: Some("Missing plugin_id".to_string()),
                installed: None,
                removed: false,
            });
        };
        let _ = inner.plugin_loader.unload(&id);
        let _ = inner.crash_guard.clear_quarantine(&id);
        match inner.plugins.uninstall(&id) {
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
        }
    })
}

/// Loads an installed pure-Rust `cdylib` plugin via `libloading`, verifying its ABI version.
#[no_mangle]
pub extern "C" fn maitils_plugin_load_json(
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
        if let Some(record) = inner.crash_guard.quarantined_entry(&id) {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some(format!("Disabled after previous crash: {}", record.reason)),
                payload: None,
            });
        }
        let Some(info) = inner.plugins.list_installed().into_iter().find(|p| p.id == id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some(format!("Plugin {id} is not installed")),
                payload: None,
            });
        };
        let _ = inner.crash_guard.begin_operation(&id, "load");
        let load_res = inner
            .plugin_loader
            .load(&PathBuf::from(&info.bundle_path), &info.manifest);
        let _ = inner.crash_guard.end_operation(&id);
        match load_res {
            Ok(manifest_json) => to_json(&NativePluginCallResult {
                ok: true,
                error: None,
                payload: Some(manifest_json),
            }),
            Err(err) => to_json(&NativePluginCallResult {
                ok: false,
                error: Some(err),
                payload: None,
            }),
        }
    })
}

/// Unloads a loaded pure-Rust `cdylib` plugin handle.
#[no_mangle]
pub extern "C" fn maitils_plugin_unload_json(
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
        let _ = inner.plugin_loader.unload(&id);
        to_json(&NativePluginCallResult {
            ok: true,
            error: None,
            payload: None,
        })
    })
}

/// Invokes `maitils_plugin_render_ui_json` on a loaded pure-Rust plugin.
#[no_mangle]
pub extern "C" fn maitils_plugin_render_ui_json(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    context_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            });
        };
        let ctx = read_optional_str(context_json).unwrap_or_else(|| "{}".into());
        match inner.plugin_loader.render_ui_json(&id, &ctx) {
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
        }
    })
}

/// Invokes `maitils_plugin_handle_event_json` on a loaded pure-Rust plugin.
#[no_mangle]
pub extern "C" fn maitils_plugin_handle_event_json(
    runtime: *mut MaitilsRuntime,
    plugin_id: *const c_char,
    context_json: *const c_char,
    event_json: *const c_char,
) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let Some(id) = read_optional_str(plugin_id) else {
            return to_json(&NativePluginCallResult {
                ok: false,
                error: Some("Missing plugin_id".into()),
                payload: None,
            });
        };
        let ctx = read_optional_str(context_json).unwrap_or_else(|| "{}".into());
        let ev = read_optional_str(event_json).unwrap_or_else(|| "{}".into());
        match inner.plugin_loader.handle_event_json(&id, &ctx, &ev) {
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
        }
    })
}

/// Envelope returned by generic per-plugin TOML storage operations.
#[derive(Serialize)]
struct PluginConfigEnvelope {
    ok: bool,
    path: String,
    config: String,
    error: Option<String>,
}

/// Replaces and saves `GeneralConfig` (including multiple plugin registries) to `general.toml`.
#[no_mangle]
pub extern "C" fn maitils_save_general_config_json(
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
                false,
                None,
                None,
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
                    false,
                    None,
                    None,
                );
            }
        };
        let changed = &parsed != inner.store.general();
        match inner.store.save_general(parsed) {
            Ok(()) => inner.operation_json(true, changed, None, false, false, false, None, None),
            Err(err) => inner.operation_json(false, false, Some(err), false, false, false, None, None),
        }
    })
}

/// Returns a JSON array of plugins quarantined after a previous Maitils crash.
#[no_mangle]
pub extern "C" fn maitils_plugins_quarantined_json(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let items: Vec<QuarantinedPlugin> =
            inner.crash_guard.quarantined_map().values().cloned().collect();
        to_json(&items)
    })
}

/// Records an atomic in-flight crash-guard marker before risky plugin operations (e.g. `native_ui`).
#[no_mangle]
pub extern "C" fn maitils_plugin_crash_guard_begin_json(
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

/// Clears the in-flight crash-guard marker after a plugin operation succeeds cleanly.
#[no_mangle]
pub extern "C" fn maitils_plugin_crash_guard_end_json(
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

/// Clears quarantine for `plugin_id` so the user can retry loading it after fixing or updating.
#[no_mangle]
pub extern "C" fn maitils_plugin_clear_quarantine_json(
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

/// Reads `<config_dir>/modules/<plugin_id>.toml` as a JSON object string.
#[no_mangle]
pub extern "C" fn maitils_plugin_config_read_json(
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

/// Atomically writes a JSON object string into `<config_dir>/modules/<plugin_id>.toml`.
#[no_mangle]
pub extern "C" fn maitils_plugin_config_write_json(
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

/// Locks `runtime`, invokes `f`, catches panics, and returns a heap-allocated C string.
fn with_runtime<F>(runtime: *mut MaitilsRuntime, f: F) -> *mut c_char
where
    F: FnOnce(&mut RuntimeInner) -> String,
{
    if runtime.is_null() {
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*runtime };
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        into_c_string(f(&mut inner))
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Reads an optional nullable UTF-8 C string into an owned `String`.
fn read_optional_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    Some(cstr.to_string_lossy().into_owned())
}

/// Parses an optional JSON array of localized application names.
fn parse_localized_names(ptr: *const c_char) -> Vec<String> {
    read_optional_str(ptr)
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .unwrap_or_default()
}

/// Serializes `value` as JSON, falling back to an empty JSON object if serialization fails.
fn to_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|_| "{}".to_string())
}

/// Converts a Rust `String` into a heap-allocated C string, stripping interior NUL bytes.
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

/// Sanitizes a raw Workspace or Dock profile name into a safe lowercase slug.
#[no_mangle]
pub extern "C" fn maitils_workspace_sanitize_id(raw: *const c_char) -> *mut c_char {
    #[derive(Serialize)]
    struct SanitizeResult {
        id: Option<String>,
    }

    let result = catch_unwind(|| {
        let input = if raw.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(raw) }.to_string_lossy().into_owned()
        };
        SanitizeResult {
            id: sanitize_profile_id(&input),
        }
    })
    .unwrap_or(SanitizeResult { id: None });
    into_c_string(to_json(&result))
}

/// Parses and sanitizes a Workspace Flow TOML profile string using `maitils-core`.
#[no_mangle]
pub extern "C" fn maitils_workspace_parse_toml_json(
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
        if toml_text.is_null() {
            return ParseResult {
                ok: false,
                profile: None,
                error: Some("Missing TOML input".into()),
            };
        }
        let raw = unsafe { CStr::from_ptr(toml_text) }
            .to_string_lossy()
            .into_owned();
        let fallback = if fallback_id.is_null() {
            String::new()
        } else {
            unsafe { CStr::from_ptr(fallback_id) }
                .to_string_lossy()
                .into_owned()
        };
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

/// Serializes a JSON `WorkspaceProfile` into formatted TOML using `maitils-core`.
#[no_mangle]
pub extern "C" fn maitils_workspace_serialize_toml_json(
    profile_json: *const c_char,
) -> *mut c_char {
    #[derive(Serialize)]
    struct SerializeResult {
        ok: bool,
        toml: Option<String>,
        error: Option<String>,
    }

    let result = catch_unwind(|| {
        if profile_json.is_null() {
            return SerializeResult {
                ok: false,
                toml: None,
                error: Some("Missing workspace profile JSON".into()),
            };
        }
        let raw = unsafe { CStr::from_ptr(profile_json) }
            .to_string_lossy()
            .into_owned();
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

/// Evaluates `AutomationConfig` JSON against an incoming `AutomationEvent` and `AutomationContext` JSON.
#[no_mangle]
pub extern "C" fn maitils_automation_evaluate_json(
    config_json: *const c_char,
    event_json: *const c_char,
    context_json: *const c_char,
) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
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

/// Validates a grouped boolean condition expression against `condition_count`.
/// Returns an empty string when valid, or an error message string when invalid.
#[no_mangle]
pub extern "C" fn maitils_automation_validate_expr(
    expr: *const c_char,
    condition_count: u32,
) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
        let raw = read_optional_str(expr).unwrap_or_default();
        match maitils_core::automation::validate_condition_expr(&raw, condition_count as usize) {
            Ok(()) => String::new(),
            Err(err) => err,
        }
    })
    .unwrap_or_else(|_| "Invalid expression".to_string());
    into_c_string(result)
}

/// Reads legacy `modules/kuranne/url-hook.toml` (falling back to `music-hook.toml`/`music-action.toml`/`muactln.toml`)
/// without deleting them and returns migrated `AutomationConfig` JSON (or empty string when none exist).
#[no_mangle]
pub extern "C" fn maitils_automation_migrate_legacy_json(config_dir: *const c_char) -> *mut c_char {
    let result = std::panic::catch_unwind(|| {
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
    fn exercises_per_module_files_superkey_and_clipboard_fifo() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ffi-{}-{nanos}", std::process::id()));
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).expect("cstring");

        let runtime = maitils_runtime_new(c_dir.as_ptr());
        assert!(!runtime.is_null());

        assert!(dir.join("general.toml").exists());
        assert!(dir.join("modules/music-hook.toml").exists());
        assert!(dir.join("modules/superkey.toml").exists());
        assert!(dir.join("modules/clipboard.toml").exists());

        unsafe {
            let first = CString::new("alpha").unwrap();
            let second = CString::new("beta").unwrap();
            let _ = take_string(maitils_clipboard_record_text(runtime, first.as_ptr(), ptr::null(), 1));
            let _ = take_string(maitils_clipboard_record_text(runtime, second.as_ptr(), ptr::null(), 2));

            let empty_query = CString::new("").unwrap();
            let listed = take_string(maitils_clipboard_search_json(runtime, empty_query.as_ptr()));
            let entries: Vec<serde_json::Value> = serde_json::from_str(&listed).unwrap();
            let alpha_id = entries
                .iter()
                .find(|e| e["preview"] == "alpha")
                .unwrap()["id"]
                .as_u64()
                .unwrap();
            let updated_text = CString::new("ALPHA").unwrap();
            let update_json = take_string(maitils_clipboard_update_text(
                runtime,
                alpha_id,
                updated_text.as_ptr(),
            ));
            assert!(update_json.contains("\"changed\":true"));

            let paste1 = take_string(maitils_clipboard_fifo_next_json(runtime));
            assert!(paste1.contains("\"ALPHA\""));
            let paste2 = take_string(maitils_clipboard_fifo_next_json(runtime));
            assert!(paste2.contains("\"beta\""));
            let empty = take_string(maitils_clipboard_fifo_next_json(runtime));
            assert!(empty.contains("\"kind\":\"empty\""));

            let query = CString::new("fifo").unwrap();
            let search_json = take_string(maitils_search_modules_json(runtime, query.as_ptr()));
            assert!(search_json.contains("Clipboard"));
        }

        maitils_runtime_free(runtime);
        let _ = fs::remove_dir_all(dir);
    }
}
