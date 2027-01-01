#ifndef MAITILS_H
#define MAITILS_H

#include "../../maitils-abi/include/maitils_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/** Opaque handle owning Maitils's thread-safe Rust core runtime and Neutral PluginBus. */
typedef struct MaitilsRuntime MaitilsRuntime;

/** Zero-allocation action returned synchronously from the Super Key event tap hot path. */
typedef struct MaitilsSuperKeyAction {
    uint8_t kind;
    uint8_t modifier_mask;
    uint16_t tap_key_code;
} MaitilsSuperKeyAction;

/* -------------------------------------------------------------------------- */
/* Core Runtime Lifecycle & QueryInterface Entry Point                        */
/* -------------------------------------------------------------------------- */

/** Creates a new runtime rooted at `config_dir` (or the default XDG directory when NULL). */
MaitilsRuntime *maitils_runtime_new(const char *config_dir);

/** Destroys a runtime previously returned by `maitils_runtime_free` (unloads plugins & flushes clipboard). */
void maitils_runtime_free(MaitilsRuntime *runtime);

/** Queries a `struct_size`-guarded Core extension vtable by capability ID (returns NULL if unsupported). */
const void *maitils_runtime_get_extension(MaitilsRuntime *runtime, const char *cap_id);

/**
 * Frees a UTF-8 string previously returned by any Core extension method.
 *
 * String & Buffer Ownership Contract (L-03):
 * - All `char *` return values from `maitils.core.*` vtables are heap-allocated, NUL-terminated
 *   UTF-8 strings owned by the caller and MUST be released via `maitils_string_free`.
 * - C# .NET P/Invoke callers MUST marshal `const char *` parameters as UTF-8
 *   (`[MarshalAs(UnmanagedType.LPUTF8Str)]`) — never default ANSI/UTF-16.
 * - Binary/length-delimited payloads use `MaitilsOwnedBuffer` released via `maitils_buffer_free`.
 */
void maitils_string_free(char *ptr);

/** Releases an owned buffer returned by Core extensions via its `free_fn`. */
void maitils_buffer_free(MaitilsOwnedBuffer buf);

/* -------------------------------------------------------------------------- */
/* Core Extension Vtables (ABI v5, QueryInterface-first)                      */
/* -------------------------------------------------------------------------- */

/** Host-level Neutral PluginBus interface (`maitils.core.bus/1`). */
typedef struct MaitilsCoreBusV1 {
    uint32_t struct_size;
    uint64_t (*subscribe)(
        MaitilsRuntime *runtime,
        const char *topic_pattern,
        MaitilsBusEventFn cb,
        void *user_data
    );
    void (*unsubscribe)(MaitilsRuntime *runtime, uint64_t sub_id);
    bool (*publish)(
        MaitilsRuntime *runtime,
        const char *topic,
        MaitilsByteSlice payload,
        const char *content_type,
        const MaitilsExtHeader *ext
    );
    uint32_t (*subscriber_count)(MaitilsRuntime *runtime, const char *topic);
    bool (*register_rpc)(
        MaitilsRuntime *runtime,
        const char *endpoint,
        MaitilsBusRpcFn cb,
        void *user_data
    );
    void (*unregister_rpc)(MaitilsRuntime *runtime, const char *endpoint);
    bool (*call_rpc)(
        MaitilsRuntime *runtime,
        const char *endpoint,
        MaitilsByteSlice req,
        const char *content_type,
        MaitilsBusReplyFn reply_fn,
        void *reply_ctx,
        const MaitilsExtHeader *ext
    );
    bool (*advertise_contract)(
        MaitilsRuntime *runtime,
        const char *contract_type,
        const char *entry_id,
        MaitilsByteSlice descriptor_json
    );
    void (*withdraw_contract)(
        MaitilsRuntime *runtime,
        const char *contract_type,
        const char *entry_id
    );
    void (*discover_contracts)(
        MaitilsRuntime *runtime,
        const char *contract_type,
        MaitilsBusDiscoverFn cb,
        void *user_data
    );
    uint64_t (*watch_topology)(
        MaitilsRuntime *runtime,
        MaitilsBusTopologyFn cb,
        void *user_data
    );
    void (*unwatch_topology)(MaitilsRuntime *runtime, uint64_t watch_id);
} MaitilsCoreBusV1;

/** Plugin lifecycle, verification, UI dispatch, and crash guard (`maitils.core.plugins/1`). */
typedef struct MaitilsCorePluginsV1 {
    uint32_t struct_size;
    char *(*list_installed_json)(MaitilsRuntime *runtime);
    char *(*install_archive_json)(
        MaitilsRuntime *runtime,
        const char *plugin_id,
        const char *archive_path,
        const char *expected_sha256
    );
    char *(*uninstall_json)(MaitilsRuntime *runtime, const char *plugin_id);
    char *(*load_json)(MaitilsRuntime *runtime, const char *plugin_id);
    char *(*unload_json)(MaitilsRuntime *runtime, const char *plugin_id);
    char *(*render_ui_json)(
        MaitilsRuntime *runtime,
        const char *plugin_id,
        const char *context_json
    );
    char *(*handle_event_json)(
        MaitilsRuntime *runtime,
        const char *plugin_id,
        const char *context_json,
        const char *event_json
    );
    char *(*quarantined_json)(MaitilsRuntime *runtime);
    char *(*crash_guard_begin_json)(
        MaitilsRuntime *runtime,
        const char *plugin_id,
        const char *phase
    );
    char *(*crash_guard_end_json)(MaitilsRuntime *runtime, const char *plugin_id);
    char *(*clear_quarantine_json)(MaitilsRuntime *runtime, const char *plugin_id);
    /** Additive (`M-04`): registers JSON array of supported UI/effect capability IDs (`NULL` clears). */
    bool (*set_supported_ui_kinds_json)(MaitilsRuntime *runtime, const char *kinds_json);
} MaitilsCorePluginsV1;

/** XDG configuration, general settings, and generic plugin TOML storage (`maitils.core.config/1`). */
typedef struct MaitilsCoreConfigV1 {
    uint32_t struct_size;
    char *(*get_state_json)(MaitilsRuntime *runtime);
    char *(*reload_config)(MaitilsRuntime *runtime);
    char *(*save_general_config_json)(MaitilsRuntime *runtime, const char *config_json);
    char *(*search_modules_json)(MaitilsRuntime *runtime, const char *query);
    char *(*plugin_config_read_json)(MaitilsRuntime *runtime, const char *plugin_id);
    char *(*plugin_config_write_json)(
        MaitilsRuntime *runtime,
        const char *plugin_id,
        const char *config_json
    );
} MaitilsCoreConfigV1;

/** Super Key state machine (`maitils.core.superkey/1`). */
typedef struct MaitilsCoreSuperKeyV1 {
    uint32_t struct_size;
    MaitilsSuperKeyAction (*handle_key)(
        MaitilsRuntime *runtime,
        uint8_t event_kind,
        uint64_t timestamp_ms
    );
    void (*reset_state)(MaitilsRuntime *runtime);
    char *(*save_config_json)(MaitilsRuntime *runtime, const char *config_json);
    char *(*reset_defaults)(MaitilsRuntime *runtime);
} MaitilsCoreSuperKeyV1;

/** Clipboard history and FIFO/LIFO queue (`maitils.core.clipboard/1`). */
typedef struct MaitilsCoreClipboardV1 {
    uint32_t struct_size;
    char *(*save_config_json)(MaitilsRuntime *runtime, const char *config_json);
    char *(*reset_defaults)(MaitilsRuntime *runtime);
    char *(*record_text)(
        MaitilsRuntime *runtime,
        const char *text,
        const char *source_app,
        uint64_t now_ms
    );
    char *(*record_files_json)(
        MaitilsRuntime *runtime,
        const char *paths_json,
        const char *source_app,
        uint64_t now_ms
    );
    char *(*record_image)(
        MaitilsRuntime *runtime,
        const uint8_t *bytes,
        size_t len,
        const char *mime,
        const char *ext,
        const char *source_app,
        uint64_t now_ms
    );
    char *(*search_json)(MaitilsRuntime *runtime, const char *query);
    char *(*fifo_next_json)(MaitilsRuntime *runtime);
    char *(*clear_fifo)(MaitilsRuntime *runtime);
    char *(*move_entry)(MaitilsRuntime *runtime, uint64_t source_id, uint64_t target_id);
    char *(*set_custom_order_json)(MaitilsRuntime *runtime, const char *ordered_ids_json);
    char *(*get_entry_json)(MaitilsRuntime *runtime, uint64_t entry_id);
    char *(*update_text)(MaitilsRuntime *runtime, uint64_t entry_id, const char *text);
    char *(*toggle_pin)(MaitilsRuntime *runtime, uint64_t entry_id);
    char *(*delete_entry)(MaitilsRuntime *runtime, uint64_t entry_id);
    char *(*clear_history)(MaitilsRuntime *runtime, bool keep_pinned);
    void (*flush)(MaitilsRuntime *runtime);
} MaitilsCoreClipboardV1;

/** Automation rule evaluator and legacy migration (`maitils.core.automation/1`). */
typedef struct MaitilsCoreAutomationV1 {
    uint32_t struct_size;
    char *(*evaluate_json)(
        const char *config_json,
        const char *event_json,
        const char *context_json
    );
    char *(*validate_expr)(const char *expr, uint32_t condition_count);
    char *(*migrate_legacy_json)(const char *config_dir);
} MaitilsCoreAutomationV1;

/** Workspace TOML parser/serializer (`maitils.core.workspace/1`). */
typedef struct MaitilsCoreWorkspaceV1 {
    uint32_t struct_size;
    char *(*sanitize_id)(const char *raw);
    char *(*parse_toml_json)(const char *toml_text, const char *fallback_id);
    char *(*serialize_toml_json)(const char *profile_json);
} MaitilsCoreWorkspaceV1;

#ifdef __cplusplus
}
#endif

#endif /* MAITILS_H */
