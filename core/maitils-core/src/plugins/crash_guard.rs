//! Persistent crash-guard sentinel that quarantines plugins when Maitils exits abnormally
//! during `dlopen` or optional native UI initialization.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

const SENTINEL_FILENAME: &str = ".crash-guard.json";

/// In-flight plugin operation recorded atomically before risky native library calls.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InFlightPlugin {
    pub plugin_id: String,
    pub phase: String,
    pub started_at_unix_ms: u64,
}

/// Quarantine record created when a previous process crashed with an `in_flight` marker on disk.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QuarantinedPlugin {
    pub plugin_id: String,
    pub phase: String,
    pub reason: String,
    pub crashed_at_unix_ms: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct CrashGuardState {
    #[serde(default)]
    in_flight: Option<InFlightPlugin>,
    #[serde(default)]
    quarantined: BTreeMap<String, QuarantinedPlugin>,
}

/// Tracks in-flight native plugin calls and quarantined plugins in `<plugins_dir>/.crash-guard.json`.
#[derive(Debug, Clone)]
pub struct PluginCrashGuard {
    sentinel_path: PathBuf,
    state: CrashGuardState,
}

impl PluginCrashGuard {
    /// Loads the sentinel file. Any lingering `in_flight` marker from a previous crash is promoted
    /// to `quarantined` immediately and persisted back to disk.
    pub fn open(plugins_dir: PathBuf) -> (Self, Option<QuarantinedPlugin>) {
        let sentinel_path = plugins_dir.join(SENTINEL_FILENAME);
        let mut state = load_state(&sentinel_path);
        let newly_quarantined = state.in_flight.take().map(|entry| {
            let reason = match entry.phase.as_str() {
                "native_ui" => format!(
                    "Maitils crashed while rendering native UI for {}",
                    entry.plugin_id
                ),
                _ => format!("Maitils crashed while loading {}", entry.plugin_id),
            };
            let record = QuarantinedPlugin {
                plugin_id: entry.plugin_id.clone(),
                phase: entry.phase,
                reason,
                crashed_at_unix_ms: now_unix_ms(),
            };
            state.quarantined.insert(entry.plugin_id, record.clone());
            record
        });

        let guard = Self {
            sentinel_path,
            state,
        };
        if newly_quarantined.is_some() {
            let _ = guard.persist();
        }
        (guard, newly_quarantined)
    }

    /// Writes an atomic `in_flight` marker before invoking risky plugin loading or native UI code.
    pub fn begin_operation(&mut self, plugin_id: &str, phase: &str) -> Result<(), String> {
        self.state.in_flight = Some(InFlightPlugin {
            plugin_id: plugin_id.to_string(),
            phase: phase.to_string(),
            started_at_unix_ms: now_unix_ms(),
        });
        self.persist()
    }

    /// Clears the `in_flight` marker after the plugin operation finishes cleanly.
    pub fn end_operation(&mut self, plugin_id: &str) -> Result<(), String> {
        let matches = self
            .state
            .in_flight
            .as_ref()
            .is_some_and(|entry| entry.plugin_id == plugin_id);
        if matches {
            self.state.in_flight = None;
            return self.persist();
        }
        Ok(())
    }

    /// Returns whether `plugin_id` is currently quarantined after a previous crash.
    pub fn is_quarantined(&self, plugin_id: &str) -> bool {
        self.state.quarantined.contains_key(plugin_id)
    }

    /// Returns the quarantine record for `plugin_id`, if present.
    pub fn quarantined_entry(&self, plugin_id: &str) -> Option<&QuarantinedPlugin> {
        self.state.quarantined.get(plugin_id)
    }

    /// Returns all currently quarantined plugins ordered by plugin ID.
    pub fn quarantined_map(&self) -> &BTreeMap<String, QuarantinedPlugin> {
        &self.state.quarantined
    }

    /// Removes `plugin_id` from quarantine and persists the updated sentinel state.
    pub fn clear_quarantine(&mut self, plugin_id: &str) -> Result<bool, String> {
        let removed = self.state.quarantined.remove(plugin_id).is_some();
        let cleared_in_flight = self
            .state
            .in_flight
            .as_ref()
            .is_some_and(|entry| entry.plugin_id == plugin_id);
        if cleared_in_flight {
            self.state.in_flight = None;
        }
        if removed || cleared_in_flight {
            self.persist()?;
        }
        Ok(removed)
    }

    fn persist(&self) -> Result<(), String> {
        if let Some(parent) = self.sentinel_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|err| format!("Failed to create crash guard directory: {err}"))?;
        }
        let encoded = serde_json::to_vec_pretty(&self.state)
            .map_err(|err| format!("Failed to encode crash guard state: {err}"))?;
        let tmp_path = self
            .sentinel_path
            .with_extension(format!("json.tmp.{}", std::process::id()));
        {
            let mut file = File::create(&tmp_path)
                .map_err(|err| format!("Failed to create temporary crash guard file: {err}"))?;
            file.write_all(&encoded)
                .map_err(|err| format!("Failed to write crash guard file: {err}"))?;
            file.sync_all()
                .map_err(|err| format!("Failed to sync crash guard file: {err}"))?;
        }
        fs::rename(&tmp_path, &self.sentinel_path)
            .map_err(|err| format!("Failed to commit crash guard file: {err}"))?;
        Ok(())
    }
}

fn load_state(path: &Path) -> CrashGuardState {
    let Ok(bytes) = fs::read(path) else {
        return CrashGuardState::default();
    };
    serde_json::from_slice(&bytes).unwrap_or_default()
}

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        std::env::temp_dir().join(format!("maitils-crash-guard-{tag}-{}-{nanos}", std::process::id()))
    }

    #[test]
    fn promotes_stale_in_flight_marker_to_quarantine_on_restart() {
        let root = temp_dir("promote");
        fs::create_dir_all(&root).expect("mkdir");

        // Process 1 begins native UI rendering and "crashes" without calling end_operation.
        let (mut guard1, initial) = PluginCrashGuard::open(root.clone());
        assert!(initial.is_none());
        guard1.begin_operation("buggy-ui", "native_ui").expect("begin");

        // Process 2 starts and detects the lingering marker.
        let (mut guard2, quarantined) = PluginCrashGuard::open(root.clone());
        let record = quarantined.expect("expected quarantined record");
        assert_eq!(record.plugin_id, "buggy-ui");
        assert_eq!(record.phase, "native_ui");
        assert!(record.reason.contains("native UI"));
        assert!(guard2.is_quarantined("buggy-ui"));

        // Clearing quarantine persists cleanly across restart.
        assert!(guard2.clear_quarantine("buggy-ui").expect("clear"));
        assert!(!guard2.is_quarantined("buggy-ui"));
        let (guard3, next) = PluginCrashGuard::open(root.clone());
        assert!(next.is_none());
        assert!(guard3.quarantined_map().is_empty());

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn clean_end_operation_does_not_quarantine_plugin() {
        let root = temp_dir("clean");
        fs::create_dir_all(&root).expect("mkdir");

        let (mut guard1, _) = PluginCrashGuard::open(root.clone());
        guard1.begin_operation("healthy", "load").expect("begin");
        guard1.end_operation("healthy").expect("end");

        let (guard2, quarantined) = PluginCrashGuard::open(root.clone());
        assert!(quarantined.is_none());
        assert!(!guard2.is_quarantined("healthy"));

        let _ = fs::remove_dir_all(root);
    }
}
