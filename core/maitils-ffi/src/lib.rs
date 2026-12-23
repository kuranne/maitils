//! C ABI bridge exposing `maitils-core` to native macOS (Swift) and Windows (C# .NET) shells.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::sync::Mutex;

use maitils_core::config::{default_config_directory, ConfigStore, MuactlnConfig};
use maitils_core::modules::{builtin_descriptors, ModuleDescriptor};
use maitils_core::muactln::{parse_media_event, MuactlnDecision, MuactlnEngine, MuactlnStatus};
use serde::Serialize;

/// Inner mutable runtime state protected by a mutex for thread-safe FFI calls.
struct RuntimeInner {
    store: ConfigStore,
    muactln: MuactlnEngine,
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
    last_config_error: Option<String>,
    last_saved_unix_ms: Option<u64>,
    descriptors: Vec<ModuleDescriptor>,
    muactln_config: MuactlnConfig,
    muactln_status: MuactlnStatus,
}

/// Result envelope returned by mutating and reload FFI operations.
#[derive(Serialize)]
struct OperationResult {
    ok: bool,
    changed: bool,
    error: Option<String>,
    adapter_restart_needed: bool,
    browser_lookup_bundle_id: Option<String>,
    decision: Option<MuactlnDecision>,
    state: RuntimeStateSnapshot,
}

/// Result envelope indicating whether the shell must inspect a browser tab URL.
#[derive(Serialize)]
struct BrowserLookupResult {
    browser_bundle_id: Option<String>,
}

impl RuntimeInner {
    /// Builds a JSON snapshot of the per-module config store and `Muactln` engine state.
    fn snapshot(&self) -> RuntimeStateSnapshot {
        RuntimeStateSnapshot {
            config_dir: self.store.config_dir().to_string_lossy().into_owned(),
            general_config_path: self.store.general_path().to_string_lossy().into_owned(),
            muactln_config_path: self.store.muactln_path().to_string_lossy().into_owned(),
            last_config_error: self.store.last_error().map(String::from),
            last_saved_unix_ms: self.store.last_saved_unix_ms(),
            descriptors: builtin_descriptors(),
            muactln_config: self.muactln.config().clone(),
            muactln_status: self.muactln.status(),
        }
    }

    /// Saves the engine's current `MuactlnConfig` back to `modules/muactln.toml`.
    fn persist_muactln(&mut self) -> Result<(), String> {
        let next = self.muactln.config().clone();
        self.store.save_muactln(next)
    }

    /// Evaluates immediate runtime side effects after any `Muactln` configuration mutation.
    fn evaluate_after_config_change(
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

        let payload = OperationResult {
            ok,
            changed,
            error,
            adapter_restart_needed: changed && adapter_changed,
            browser_lookup_bundle_id,
            decision,
            state: self.snapshot(),
        };
        to_json(&payload)
    }
}

/// Creates a new `MaitilsRuntime` rooted at `config_dir` (or the default XDG directory when NULL).
#[no_mangle]
pub extern "C" fn maitils_runtime_new(config_dir: *const c_char) -> *mut MaitilsRuntime {
    let result = catch_unwind(|| {
        let dir = read_optional_str(config_dir)
            .filter(|s| !s.trim().is_empty())
            .map(|raw| {
                let path = PathBuf::from(raw);
                // Accept a `.toml` file path gracefully by using its containing directory.
                if path.extension().and_then(|e| e.to_str()) == Some("toml") {
                    path.parent()
                        .map(PathBuf::from)
                        .unwrap_or_else(default_config_directory)
                } else {
                    path
                }
            })
            .unwrap_or_else(default_config_directory);

        let store = ConfigStore::open(dir);
        let muactln = MuactlnEngine::new(store.muactln().clone());
        Box::into_raw(Box::new(MaitilsRuntime {
            inner: Mutex::new(RuntimeInner { store, muactln }),
        }))
    });

    result.unwrap_or(ptr::null_mut())
}

/// Frees a `MaitilsRuntime` previously created by `maitils_runtime_new`.
#[no_mangle]
pub extern "C" fn maitils_runtime_free(runtime: *mut MaitilsRuntime) {
    if runtime.is_null() {
        return;
    }
    let _ = catch_unwind(|| unsafe {
        drop(Box::from_raw(runtime));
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
                return inner.evaluate_after_config_change(false, Ok(()), false);
            }
            let loaded = inner.store.muactln().clone();
            let flags = inner.muactln.update_config(loaded);
            inner.evaluate_after_config_change(true, Ok(()), flags.adapter_changed)
        }
        Err(message) => inner.evaluate_after_config_change(false, Err(message), false),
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
            return inner.evaluate_after_config_change(
                false,
                Err("Missing config JSON".to_string()),
                false,
            );
        };
        let parsed: MuactlnConfig = match serde_json::from_str::<MuactlnConfig>(&raw) {
            Ok(cfg) => cfg.sanitized(),
            Err(err) => {
                return inner.evaluate_after_config_change(
                    false,
                    Err(format!("Invalid Muactln config JSON: {err}")),
                    false,
                );
            }
        };
        let changed = inner.muactln.config() != &parsed;
        let flags = inner.muactln.update_config(parsed);
        let save_result = inner.persist_muactln();
        inner.evaluate_after_config_change(changed, save_result, flags.adapter_changed)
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
        inner.evaluate_after_config_change(changed, save_result, false)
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
        inner.evaluate_after_config_change(changed, save_result, false)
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
        inner.evaluate_after_config_change(changed, save_result, false)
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
        inner.evaluate_after_config_change(changed, save_result, false)
    })
}

/// Resets `Muactln` settings to defaults (preserving `enabled`), saves TOML, and returns immediate decision.
#[no_mangle]
pub extern "C" fn maitils_muactln_reset_defaults(runtime: *mut MaitilsRuntime) -> *mut c_char {
    with_runtime(runtime, |inner| {
        let flags = inner.muactln.reset_defaults();
        let save_result = inner.persist_muactln();
        inner.evaluate_after_config_change(true, save_result, flags.adapter_changed)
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
    fn exercises_per_module_files_and_immediate_reload_decisions() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("maitils-ffi-{}-{nanos}", std::process::id()));
        let c_dir = CString::new(dir.to_string_lossy().as_ref()).expect("cstring");

        let runtime = maitils_runtime_new(c_dir.as_ptr());
        assert!(!runtime.is_null());

        let general_path = dir.join("general.toml");
        let muactln_path = dir.join("modules/muactln.toml");
        assert!(general_path.exists());
        assert!(muactln_path.exists());

        unsafe {
            let media = CString::new(
                r#"{"payload":{"bundleIdentifier":"com.spotify.client","playing":true}}"#,
            )
            .unwrap();
            let initial_decision = take_string(maitils_muactln_process_media_line(
                runtime,
                media.as_ptr(),
                ptr::null(),
                ptr::null(),
            ));
            assert!(initial_decision.contains("\"delay_ms\":3000"));

            // Edit muactln.toml on disk and verify reload returns immediate delay_ms = 0.
            let disk = fs::read_to_string(&muactln_path).expect("read muactln.toml");
            let edited = disk.replace(
                "wallpapermachine://apply?id=3837239839",
                "https://example.com/live-now",
            );
            fs::write(&muactln_path, edited).expect("write muactln.toml");

            let reloaded = take_string(maitils_reload_config(runtime));
            assert!(reloaded.contains("\"changed\":true"));
            assert!(reloaded.contains("\"delay_ms\":0"));
            assert!(reloaded.contains("https://example.com/live-now"));

            let query = CString::new("music").unwrap();
            let search_json = take_string(maitils_search_modules_json(runtime, query.as_ptr()));
            assert!(search_json.contains("Muactln"));
        }

        maitils_runtime_free(runtime);
        let _ = fs::remove_dir_all(dir);
    }
}
