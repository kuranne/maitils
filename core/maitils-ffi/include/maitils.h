#ifndef MAITILS_H
#define MAITILS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Opaque handle owning Maitils's thread-safe Rust core runtime. */
typedef struct MaitilsRuntime MaitilsRuntime;

/** Zero-allocation action returned synchronously from the Super Key event tap hot path. */
typedef struct MaitilsSuperKeyAction {
    uint8_t kind;
    uint8_t modifier_mask;
    uint16_t tap_key_code;
} MaitilsSuperKeyAction;

/**
 * Creates a new runtime rooted at `config_dir` (or the default XDG directory when NULL).
 * If a path ending in `.toml` is supplied, its parent directory is used.
 */
MaitilsRuntime *maitils_runtime_new(const char *config_dir);

/** Destroys a runtime previously returned by `maitils_runtime_new`. */
void maitils_runtime_free(MaitilsRuntime *runtime);

/** Frees a UTF-8 string previously returned by any `maitils_*` function. */
void maitils_string_free(char *ptr);

/** Returns a JSON snapshot of config paths, errors, module descriptors, and module states. */
char *maitils_get_state_json(MaitilsRuntime *runtime);

/** Reloads all per-module TOML files from disk and returns a JSON `OperationResult`. */
char *maitils_reload_config(MaitilsRuntime *runtime);

/** Replaces and saves `MuactlnConfig` from JSON, returning an immediate `OperationResult`. */
char *maitils_save_muactln_config_json(MaitilsRuntime *runtime, const char *config_json);

/** Adds an app entry to `Muactln`'s whitelist and saves `modules/muactln.toml`. */
char *maitils_muactln_add_app(MaitilsRuntime *runtime, const char *entry);

/** Removes an app entry from `Muactln`'s whitelist and saves `modules/muactln.toml`. */
char *maitils_muactln_remove_app(MaitilsRuntime *runtime, const char *entry);

/** Normalizes and adds a website entry to `Muactln`'s whitelist and saves `modules/muactln.toml`. */
char *maitils_muactln_add_website(MaitilsRuntime *runtime, const char *entry);

/** Removes a website entry from `Muactln`'s whitelist and saves `modules/muactln.toml`. */
char *maitils_muactln_remove_website(MaitilsRuntime *runtime, const char *entry);

/** Restores default `Muactln` settings (preserving `enabled`) and saves `modules/muactln.toml`. */
char *maitils_muactln_reset_defaults(MaitilsRuntime *runtime);

/** Returns a JSON `MuactlnDecision` for an immediate manual play/pause trigger test. */
char *maitils_muactln_prepare_manual_trigger(MaitilsRuntime *runtime, bool is_play);

/** Checks whether the OS shell must query the active browser tab URL before evaluation. */
char *maitils_muactln_check_browser_lookup(
    MaitilsRuntime *runtime,
    const char *raw_media_json,
    const char *localized_names_json
);

/** Evaluates a raw JSON media line and returns a JSON `MuactlnDecision`. */
char *maitils_muactln_process_media_line(
    MaitilsRuntime *runtime,
    const char *raw_media_json,
    const char *localized_names_json,
    const char *browser_tab_url
);

/** Re-evaluates the cached media event using a freshly queried active browser tab URL. */
char *maitils_muactln_reevaluate_with_browser_tab(
    MaitilsRuntime *runtime,
    const char *browser_tab_url
);

/** Records the outcome of executing a scheduled trigger link in the native OS shell. */
void maitils_muactln_record_trigger_outcome(
    MaitilsRuntime *runtime,
    const char *url,
    const char *label,
    const char *error_message,
    bool skipped_not_running
);

/** Processes one Super Key event synchronously with zero heap allocation. */
MaitilsSuperKeyAction maitils_superkey_handle_key(
    MaitilsRuntime *runtime,
    uint8_t event_kind,
    uint64_t timestamp_ms
);

/** Clears any stuck Super Key press/chord state back to Idle. */
void maitils_superkey_reset_state(MaitilsRuntime *runtime);

/** Replaces and saves `SuperKeyConfig` from JSON, returning an `OperationResult`. */
char *maitils_save_superkey_config_json(MaitilsRuntime *runtime, const char *config_json);

/** Restores default `Super Key` settings (preserving `enabled`) and saves `modules/superkey.toml`. */
char *maitils_superkey_reset_defaults(MaitilsRuntime *runtime);

/** Replaces and saves `ClipboardConfig` from JSON, returning an `OperationResult`. */
char *maitils_save_clipboard_config_json(MaitilsRuntime *runtime, const char *config_json);

/** Restores default `Clipboard` settings (preserving `enabled`) and saves `modules/clipboard.toml`. */
char *maitils_clipboard_reset_defaults(MaitilsRuntime *runtime);

/** Records copied plain text into clipboard history and Always-on FIFO queue. */
char *maitils_clipboard_record_text(
    MaitilsRuntime *runtime,
    const char *text,
    const char *source_app,
    uint64_t now_ms
);

/** Records zero-copy file URL references from a JSON array of absolute path strings. */
char *maitils_clipboard_record_files_json(
    MaitilsRuntime *runtime,
    const char *paths_json,
    const char *source_app,
    uint64_t now_ms
);

/** Records capped raw image bytes under `blobs/` when allowed and within `max_image_bytes`. */
char *maitils_clipboard_record_image(
    MaitilsRuntime *runtime,
    const uint8_t *bytes,
    size_t len,
    const char *mime,
    const char *ext,
    const char *source_app,
    uint64_t now_ms
);

/** Searches clipboard history and returns a JSON array of `ClipboardEntryView`. */
char *maitils_clipboard_search_json(MaitilsRuntime *runtime, const char *query);

/** Pops and returns the next unpasted item in FIFO order as a JSON `ClipboardAction`. */
char *maitils_clipboard_fifo_next_json(MaitilsRuntime *runtime);

/** Clears the pending FIFO queue without deleting clipboard history. */
char *maitils_clipboard_clear_fifo(MaitilsRuntime *runtime);

/** Moves `source_id` to `target_id`'s slot in both history order and sequential paste queue. */
char *maitils_clipboard_move_entry(
    MaitilsRuntime *runtime,
    uint64_t source_id,
    uint64_t target_id
);

/** Promotes `ordered_ids_json` (JSON array of IDs) to `#1, #2, ...` in queue and top of history. */
char *maitils_clipboard_set_custom_order_json(
    MaitilsRuntime *runtime,
    const char *ordered_ids_json
);

/** Returns a JSON `ClipboardAction` for pasting a specific history entry by ID. */
char *maitils_clipboard_get_entry_json(MaitilsRuntime *runtime, uint64_t entry_id);

/** Updates a clipboard text entry in place while preserving pin state and queue order. */
char *maitils_clipboard_update_text(
    MaitilsRuntime *runtime,
    uint64_t entry_id,
    const char *text
);

/** Toggles pin state for a clipboard history entry. */
char *maitils_clipboard_toggle_pin(MaitilsRuntime *runtime, uint64_t entry_id);

/** Deletes a clipboard history entry and cleans up any unreferenced image blob. */
char *maitils_clipboard_delete_entry(MaitilsRuntime *runtime, uint64_t entry_id);

/** Clears clipboard history (keeping pinned items when `keep_pinned` is true). */
char *maitils_clipboard_clear_history(MaitilsRuntime *runtime, bool keep_pinned);

/** Flushes pending clipboard history changes to disk when persistence is enabled. */
void maitils_clipboard_flush(MaitilsRuntime *runtime);

/** Returns a JSON array of module descriptors matching `query`. */
char *maitils_search_modules_json(MaitilsRuntime *runtime, const char *query);

/** Returns a JSON array of installed `InstalledPluginInfo` bundles. */
char *maitils_plugins_list_installed_json(MaitilsRuntime *runtime);

/** Verifies SHA-256, extracts, and installs a `.tar.gz` plugin archive. */
char *maitils_plugins_install_archive_json(
    MaitilsRuntime *runtime,
    const char *plugin_id,
    const char *archive_path,
    const char *expected_sha256
);

/** Uninstalls `<plugin_id>.maitilsplugin` from disk without deleting user config TOML files. */
char *maitils_plugins_uninstall_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Loads an installed pure-Rust `cdylib` plugin via `libloading`, verifying its ABI version. */
char *maitils_plugin_load_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Unloads a loaded pure-Rust `cdylib` plugin handle. */
char *maitils_plugin_unload_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Invokes `maitils_plugin_render_ui_json` on a loaded pure-Rust plugin. */
char *maitils_plugin_render_ui_json(
    MaitilsRuntime *runtime,
    const char *plugin_id,
    const char *context_json
);

/** Invokes `maitils_plugin_handle_event_json` on a loaded pure-Rust plugin. */
char *maitils_plugin_handle_event_json(
    MaitilsRuntime *runtime,
    const char *plugin_id,
    const char *context_json,
    const char *event_json
);

/** Returns a JSON array of plugins quarantined after a previous Maitils crash. */
char *maitils_plugins_quarantined_json(MaitilsRuntime *runtime);

/** Records an atomic in-flight crash-guard marker before risky plugin operations. */
char *maitils_plugin_crash_guard_begin_json(
    MaitilsRuntime *runtime,
    const char *plugin_id,
    const char *phase
);

/** Clears the in-flight crash-guard marker after a plugin operation finishes cleanly. */
char *maitils_plugin_crash_guard_end_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Clears crash quarantine for `plugin_id` so the user can retry loading it. */
char *maitils_plugin_clear_quarantine_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Replaces and saves `GeneralConfig` (including multiple plugin registries) to `general.toml`. */
char *maitils_save_general_config_json(MaitilsRuntime *runtime, const char *config_json);

/** Reads generic per-plugin TOML storage (`modules/<plugin_id>.toml`) as JSON. */
char *maitils_plugin_config_read_json(MaitilsRuntime *runtime, const char *plugin_id);

/** Atomically writes a JSON object to generic per-plugin TOML storage (`modules/<plugin_id>.toml`). */
char *maitils_plugin_config_write_json(
    MaitilsRuntime *runtime,
    const char *plugin_id,
    const char *config_json
);

/** Sanitizes a raw Workspace or Dock profile name into a safe lowercase slug (JSON envelope). */
char *maitils_workspace_sanitize_id(const char *raw);

/** Parses and sanitizes a Workspace Flow TOML profile string using `maitils-core`. */
char *maitils_workspace_parse_toml_json(const char *toml_text, const char *fallback_id);

/** Serializes a JSON `WorkspaceProfile` into formatted TOML using `maitils-core`. */
char *maitils_workspace_serialize_toml_json(const char *profile_json);

/** Evaluates `AutomationConfig` JSON against an event and context JSON, returning `EvaluatedAutomationPlan[]` JSON. */
char *maitils_automation_evaluate_json(
    const char *config_json,
    const char *event_json,
    const char *context_json
);

/** Validates a grouped boolean condition expression against `condition_count`. Empty string = valid. */
char *maitils_automation_validate_expr(const char *expr, uint32_t condition_count);

/** Migrates legacy `url-hook.toml`/`music-hook.toml`/`music-action.toml`/`muactln.toml` into `AutomationConfig` JSON without deleting legacy files. */
char *maitils_automation_migrate_legacy_json(const char *config_dir);

#ifdef __cplusplus
}
#endif

#endif
