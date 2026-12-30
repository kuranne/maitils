#ifndef MAITILS_ABI_H
#define MAITILS_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Major ABI version incremented only on breaking binary contract changes. */
#define MAITILS_ABI_MAJOR 5u

/** Minor ABI version incremented on additive backward-compatible extensions. */
#define MAITILS_ABI_MINOR 0u

/** Extension flag indicating an unknown `type_id` must be rejected by the receiver. */
#define MAITILS_EXT_FLAG_MUST_UNDERSTAND 1u

/* -------------------------------------------------------------------------- */
/* Standard Capability IDs                                                    */
/* -------------------------------------------------------------------------- */

#define MAITILS_CAP_PLUGIN_FACTORY_V1        "maitils.plugin.factory/1"
#define MAITILS_CAP_PLUGIN_UI_DECLARATIVE_V1 "maitils.plugin.ui.declarative/1"
#define MAITILS_CAP_PLUGIN_BUS_INTEREST_V1   "maitils.plugin.bus.interest/1"

#define MAITILS_CAP_HOST_BUS_V1     "maitils.host.bus/1"
#define MAITILS_CAP_HOST_CONFIG_V1  "maitils.host.config/1"
#define MAITILS_CAP_HOST_UI_CAPS_V1 "maitils.host.ui.caps/1"

#define MAITILS_CAP_CORE_BUS_V1        "maitils.core.bus/1"
#define MAITILS_CAP_CORE_PLUGINS_V1    "maitils.core.plugins/1"
#define MAITILS_CAP_CORE_CONFIG_V1     "maitils.core.config/1"
#define MAITILS_CAP_CORE_SUPERKEY_V1   "maitils.core.superkey/1"
#define MAITILS_CAP_CORE_CLIPBOARD_V1  "maitils.core.clipboard/1"
#define MAITILS_CAP_CORE_AUTOMATION_V1 "maitils.core.automation/1"
#define MAITILS_CAP_CORE_WORKSPACE_V1  "maitils.core.workspace/1"

/* -------------------------------------------------------------------------- */
/* Buffers & Extensible Header Chain                                          */
/* -------------------------------------------------------------------------- */

/** Borrowed read-only byte slice passed across the C ABI (zero copy). */
typedef struct MaitilsByteSlice {
    const uint8_t *ptr;
    size_t len;
} MaitilsByteSlice;

/** Allocator-owned byte buffer; receiver must release it via `free_fn`. */
typedef struct MaitilsOwnedBuffer {
    uint8_t *ptr;
    size_t len;
    void (*free_fn)(uint8_t *ptr, size_t len, void *alloc_ctx);
    void *alloc_ctx;
} MaitilsOwnedBuffer;

/** Vulkan/OpenXR-style extension chain header keyed by 64-bit FNV-1a hash. */
typedef struct MaitilsExtHeader {
    uint64_t type_id;
    uint32_t struct_size;
    uint32_t flags;
    const struct MaitilsExtHeader *next;
} MaitilsExtHeader;

/* -------------------------------------------------------------------------- */
/* Bidirectional QueryInterface (Host <-> Plugin)                             */
/* -------------------------------------------------------------------------- */

/** Bound host interface passed to a plugin instance (stamped with plugin_id). */
typedef struct MaitilsHost {
    uint32_t struct_size;
    uint32_t abi_minor;
    void *host_data;
    const void *(*get_extension)(const struct MaitilsHost *host, const char *cap_id);
} MaitilsHost;

/** Stateful plugin instance vtable owned by the host loader. */
typedef struct MaitilsPlugin {
    uint32_t struct_size;
    void *plugin_data;
    bool (*init)(struct MaitilsPlugin *self);
    bool (*start)(struct MaitilsPlugin *self);
    void (*stop)(struct MaitilsPlugin *self);
    void (*destroy)(struct MaitilsPlugin *self);
    const void *(*get_extension)(const struct MaitilsPlugin *self, const char *cap_id);
} MaitilsPlugin;

/** Factory interface exported under `maitils.plugin.factory/1`. */
typedef struct MaitilsPluginFactoryV1 {
    uint32_t struct_size;
    MaitilsOwnedBuffer (*get_manifest_json)(void);
    struct MaitilsPlugin *(*create_plugin)(
        const struct MaitilsHost *host,
        const MaitilsExtHeader *ext
    );
} MaitilsPluginFactoryV1;

/** Single entry-point table returned by `maitils_plugin_entry()`. */
typedef struct MaitilsPluginEntry {
    uint32_t struct_size;
    uint32_t abi_major;
    uint32_t abi_minor;
    const void *(*get_factory)(const char *factory_id);
} MaitilsPluginEntry;

/* -------------------------------------------------------------------------- */
/* Plugin Extension Vtables                                                   */
/* -------------------------------------------------------------------------- */

/** Declarative UI extension (`maitils.plugin.ui.declarative/1`). */
typedef struct MaitilsPluginDeclarativeUiV1 {
    uint32_t struct_size;
    MaitilsOwnedBuffer (*render_ui)(
        struct MaitilsPlugin *self,
        MaitilsByteSlice context_json,
        const MaitilsExtHeader *ext
    );
    MaitilsOwnedBuffer (*handle_event)(
        struct MaitilsPlugin *self,
        MaitilsByteSlice context_json,
        MaitilsByteSlice event_json,
        const MaitilsExtHeader *ext
    );
} MaitilsPluginDeclarativeUiV1;

/** Optional lazy topic-interest callback (`maitils.plugin.bus.interest/1`). */
typedef struct MaitilsPluginBusInterestV1 {
    uint32_t struct_size;
    void (*on_topic_interest)(
        struct MaitilsPlugin *self,
        const char *topic,
        uint32_t subscriber_count
    );
} MaitilsPluginBusInterestV1;

/* -------------------------------------------------------------------------- */
/* Neutral Dynamic PluginBus Callback Types                                   */
/* -------------------------------------------------------------------------- */

/** Callback invoked when a matching bus event is published. */
typedef void (*MaitilsBusEventFn)(
    const char *topic,
    MaitilsByteSlice payload,
    const char *content_type,
    const MaitilsExtHeader *ext,
    void *user_data
);

/** Callback delivering an RPC response payload or UTF-8 error message. */
typedef void (*MaitilsBusReplyFn)(
    bool ok,
    MaitilsByteSlice payload,
    const char *content_type,
    const char *error_utf8,
    void *user_data
);

/** Callback handling an incoming RPC request on a registered endpoint. */
typedef void (*MaitilsBusRpcFn)(
    const char *endpoint,
    MaitilsByteSlice req,
    const char *content_type,
    const MaitilsExtHeader *ext,
    MaitilsBusReplyFn reply_fn,
    void *reply_ctx,
    void *user_data
);

/** Visitor callback invoked for each matching contract entry during discovery. */
typedef void (*MaitilsBusDiscoverFn)(
    const char *contract_type,
    const char *entry_id,
    const char *owner_id,
    MaitilsByteSlice descriptor_json,
    void *user_data
);

/** Callback fired when subscriber count for a watched topic prefix changes. */
typedef void (*MaitilsBusInterestFn)(
    const char *topic,
    uint32_t subscriber_count,
    void *user_data
);

/** Callback fired when bus contracts or registered owners change. */
typedef void (*MaitilsBusTopologyFn)(void *user_data);

/* -------------------------------------------------------------------------- */
/* Host Extension Vtables (provided to plugins via MaitilsHost)               */
/* -------------------------------------------------------------------------- */

/** Plugin-scoped Neutral PluginBus interface (`maitils.host.bus/1`). */
typedef struct MaitilsHostBusV1 {
    uint32_t struct_size;
    uint64_t (*subscribe)(
        const struct MaitilsHost *host,
        const char *topic_pattern,
        MaitilsBusEventFn cb,
        void *user_data
    );
    void (*unsubscribe)(const struct MaitilsHost *host, uint64_t sub_id);
    bool (*publish)(
        const struct MaitilsHost *host,
        const char *topic,
        MaitilsByteSlice payload,
        const char *content_type,
        const MaitilsExtHeader *ext
    );
    uint32_t (*subscriber_count)(const struct MaitilsHost *host, const char *topic);
    bool (*register_rpc)(
        const struct MaitilsHost *host,
        const char *endpoint,
        MaitilsBusRpcFn cb,
        void *user_data
    );
    void (*unregister_rpc)(const struct MaitilsHost *host, const char *endpoint);
    bool (*call_rpc)(
        const struct MaitilsHost *host,
        const char *endpoint,
        MaitilsByteSlice req,
        const char *content_type,
        MaitilsBusReplyFn reply_fn,
        void *reply_ctx,
        const MaitilsExtHeader *ext
    );
    bool (*advertise_contract)(
        const struct MaitilsHost *host,
        const char *contract_type,
        const char *entry_id,
        MaitilsByteSlice descriptor_json
    );
    void (*withdraw_contract)(
        const struct MaitilsHost *host,
        const char *contract_type,
        const char *entry_id
    );
    void (*discover_contracts)(
        const struct MaitilsHost *host,
        const char *contract_type,
        MaitilsBusDiscoverFn cb,
        void *user_data
    );
    uint64_t (*watch_interest)(
        const struct MaitilsHost *host,
        const char *topic_prefix,
        MaitilsBusInterestFn cb,
        void *user_data
    );
    void (*unwatch_interest)(const struct MaitilsHost *host, uint64_t watch_id);
} MaitilsHostBusV1;

/** Plugin-scoped TOML config access (`maitils.host.config/1`). */
typedef struct MaitilsHostConfigV1 {
    uint32_t struct_size;
    MaitilsOwnedBuffer (*read_config_json)(const struct MaitilsHost *host);
    MaitilsOwnedBuffer (*write_config_json)(
        const struct MaitilsHost *host,
        MaitilsByteSlice config_json
    );
} MaitilsHostConfigV1;

/** Host UI capability query (`maitils.host.ui.caps/1`). */
typedef struct MaitilsHostUiCapsV1 {
    uint32_t struct_size;
    bool (*supports_kind)(const struct MaitilsHost *host, const char *kind_id);
} MaitilsHostUiCapsV1;

/** Function pointer type for the single symbol exported by every ABI v5 plugin library. */
typedef const MaitilsPluginEntry *(*MaitilsPluginEntryFn)(void);

#ifdef __cplusplus
}
#endif

#endif /* MAITILS_ABI_H */
