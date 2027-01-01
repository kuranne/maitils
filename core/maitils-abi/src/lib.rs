//! Zero-dependency pure `#[repr(C)]` ABI contract shared by Maitils host, core, and plugins.
//!
//! Mirrors `core/maitils-abi/include/maitils_abi.h` byte-for-byte.

use std::ffi::{c_char, c_void};
use std::ptr;
use std::slice;

/// Major ABI version incremented only on breaking binary contract changes.
pub const MAITILS_ABI_MAJOR: u32 = 5;

/// Minor ABI version incremented on additive backward-compatible extensions.
pub const MAITILS_ABI_MINOR: u32 = 0;

/// Extension flag indicating an unknown `type_id` must be rejected by the receiver.
pub const MAITILS_EXT_FLAG_MUST_UNDERSTAND: u32 = 1;

// Standard Capability IDs (must match `maitils_abi.h`).
pub const CAP_PLUGIN_FACTORY_V1: &str = "maitils.plugin.factory/1";
pub const CAP_PLUGIN_UI_DECLARATIVE_V1: &str = "maitils.plugin.ui.declarative/1";
pub const CAP_PLUGIN_BUS_INTEREST_V1: &str = "maitils.plugin.bus.interest/1";

pub const CAP_HOST_BUS_V1: &str = "maitils.host.bus/1";
pub const CAP_HOST_CONFIG_V1: &str = "maitils.host.config/1";
pub const CAP_HOST_UI_CAPS_V1: &str = "maitils.host.ui.caps/1";

pub const CAP_CORE_BUS_V1: &str = "maitils.core.bus/1";
pub const CAP_CORE_PLUGINS_V1: &str = "maitils.core.plugins/1";
pub const CAP_CORE_CONFIG_V1: &str = "maitils.core.config/1";
pub const CAP_CORE_SUPERKEY_V1: &str = "maitils.core.superkey/1";
pub const CAP_CORE_CLIPBOARD_V1: &str = "maitils.core.clipboard/1";
pub const CAP_CORE_AUTOMATION_V1: &str = "maitils.core.automation/1";
pub const CAP_CORE_WORKSPACE_V1: &str = "maitils.core.workspace/1";

/// Computes a deterministic 64-bit FNV-1a hash for namespaced `MaitilsExtHeader.type_id` values.
pub const fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut i = 0;
    while i < bytes.len() {
        hash ^= bytes[i] as u64;
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        i += 1;
    }
    hash
}

/// Borrowed read-only byte slice passed across the C ABI (zero copy).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MaitilsByteSlice {
    pub ptr: *const u8,
    pub len: usize,
}

impl MaitilsByteSlice {
    /// Returns an empty slice with a null pointer.
    pub const fn empty() -> Self {
        Self {
            ptr: ptr::null(),
            len: 0,
        }
    }

    /// Borrows a Rust byte slice as a `MaitilsByteSlice`.
    pub fn from_bytes(bytes: &[u8]) -> Self {
        if bytes.is_empty() {
            Self::empty()
        } else {
            Self {
                ptr: bytes.as_ptr(),
                len: bytes.len(),
            }
        }
    }

    /// Converts this slice into a borrowed Rust `&[u8]`.
    ///
    /// # Safety
    /// If `self.len > 0`, `self.ptr` must be valid for reads of `self.len` bytes.
    pub unsafe fn as_bytes<'a>(&self) -> &'a [u8] {
        if self.ptr.is_null() || self.len == 0 {
            &[]
        } else {
            slice::from_raw_parts(self.ptr, self.len)
        }
    }
}

/// Deallocator callback signature for [`MaitilsOwnedBuffer`].
pub type MaitilsBufferFreeFn =
    unsafe extern "C" fn(ptr: *mut u8, len: usize, alloc_ctx: *mut c_void);

unsafe extern "C" fn free_boxed_slice(ptr: *mut u8, len: usize, _alloc_ctx: *mut c_void) {
    if !ptr.is_null() && len > 0 {
        let raw_slice = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(raw_slice));
    }
}

/// Allocator-owned byte buffer transferred across the C ABI.
///
/// Receivers must release it using `free_fn` (or [`MaitilsOwnedBuffer::into_vec`] / [`MaitilsOwnedBuffer::free`])
/// so memory is always returned to the originating binary's allocator.
#[repr(C)]
#[derive(Debug)]
pub struct MaitilsOwnedBuffer {
    pub ptr: *mut u8,
    pub len: usize,
    pub free_fn: Option<MaitilsBufferFreeFn>,
    pub alloc_ctx: *mut c_void,
}

impl MaitilsOwnedBuffer {
    /// Returns an empty buffer requiring no deallocation.
    pub const fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            free_fn: None,
            alloc_ctx: ptr::null_mut(),
        }
    }

    /// Moves a `Vec<u8>` into an owned C-ABI buffer freed by this crate's allocator.
    pub fn from_vec(data: Vec<u8>) -> Self {
        if data.is_empty() {
            return Self::empty();
        }
        let boxed: Box<[u8]> = data.into_boxed_slice();
        let len = boxed.len();
        let ptr = Box::into_raw(boxed) as *mut u8;
        Self {
            ptr,
            len,
            free_fn: Some(free_boxed_slice),
            alloc_ctx: ptr::null_mut(),
        }
    }

    /// Moves a UTF-8 `String` into an owned C-ABI buffer.
    pub fn from_string(text: String) -> Self {
        Self::from_vec(text.into_bytes())
    }

    /// Copies the bytes into a `Vec<u8>` owned by the caller and releases this buffer via `free_fn`.
    ///
    /// # Safety
    /// If `self.len > 0`, `self.ptr` must be valid for reads of `self.len` bytes and `self.free_fn`
    /// must match the allocator that produced `self.ptr`.
    pub unsafe fn into_vec(mut self) -> Vec<u8> {
        let out = if self.ptr.is_null() || self.len == 0 {
            Vec::new()
        } else {
            slice::from_raw_parts(self.ptr, self.len).to_vec()
        };
        self.free();
        out
    }

    /// Copies the bytes as lossy UTF-8 and releases this buffer via `free_fn`.
    ///
    /// # Safety
    /// Same requirements as [`Self::into_vec`].
    pub unsafe fn into_string_lossy(self) -> String {
        let bytes = self.into_vec();
        String::from_utf8(bytes).unwrap_or_else(|err| String::from_utf8_lossy(&err.into_bytes()).into_owned())
    }

    /// Releases the backing memory via `free_fn` and resets this buffer to empty.
    ///
    /// # Safety
    /// `self.free_fn` must match the allocator that produced `self.ptr`.
    pub unsafe fn free(&mut self) {
        let ptr = self.ptr;
        let len = self.len;
        let free_fn = self.free_fn.take();
        let ctx = self.alloc_ctx;
        self.ptr = ptr::null_mut();
        self.len = 0;
        self.alloc_ctx = ptr::null_mut();
        if let Some(free) = free_fn {
            free(ptr, len, ctx);
        }
    }
}

/// Vulkan/OpenXR-style extension chain header keyed by a 64-bit FNV-1a `type_id`.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct MaitilsExtHeader {
    pub type_id: u64,
    pub struct_size: u32,
    pub flags: u32,
    pub next: *const MaitilsExtHeader,
}

/// Maximum nodes traversed in an extension chain before aborting to prevent cyclic hangs (`M-02`).
pub const MAX_EXT_CHAIN_LEN: usize = 64;

/// Sentinel error returned by [`walk_ext_chain`] for cyclic chains or truncated `struct_size`.
pub const MAITILS_EXT_ERR_INVALID_CHAIN: u64 = u64::MAX;

/// Walks an extension header chain.
///
/// For each node, `visitor` returns `true` if it understood/handled the node or `false` if unknown.
/// Unknown nodes flagged with [`MAITILS_EXT_FLAG_MUST_UNDERSTAND`] abort traversal and return `Err(type_id)`.
/// Cycles exceeding [`MAX_EXT_CHAIN_LEN`] or headers smaller than `size_of::<MaitilsExtHeader>()`
/// return `Err(MAITILS_EXT_ERR_INVALID_CHAIN)`.
///
/// # Safety
/// Every reachable `MaitilsExtHeader` pointer in the chain must be valid and properly aligned.
pub unsafe fn walk_ext_chain<F>(
    mut head: *const MaitilsExtHeader,
    mut visitor: F,
) -> Result<(), u64>
where
    F: FnMut(&MaitilsExtHeader) -> bool,
{
    let mut steps: usize = 0;
    while !head.is_null() {
        if steps >= MAX_EXT_CHAIN_LEN {
            return Err(MAITILS_EXT_ERR_INVALID_CHAIN);
        }
        let header = &*head;
        if (header.struct_size as usize) < size_of::<MaitilsExtHeader>() {
            return Err(MAITILS_EXT_ERR_INVALID_CHAIN);
        }
        let handled = visitor(header);
        if !handled && (header.flags & MAITILS_EXT_FLAG_MUST_UNDERSTAND) != 0 {
            return Err(header.type_id);
        }
        head = header.next;
        steps += 1;
    }
    Ok(())
}

/// Bound host interface passed to a plugin instance (stamped with verified `plugin_id`).
#[repr(C)]
pub struct MaitilsHost {
    pub struct_size: u32,
    pub abi_minor: u32,
    pub host_data: *mut c_void,
    pub get_extension:
        Option<unsafe extern "C" fn(host: *const MaitilsHost, cap_id: *const c_char) -> *const c_void>,
}

/// Stateful plugin instance vtable owned by the host loader.
#[repr(C)]
pub struct MaitilsPlugin {
    pub struct_size: u32,
    pub plugin_data: *mut c_void,
    pub init: Option<unsafe extern "C" fn(self_: *mut MaitilsPlugin) -> bool>,
    pub start: Option<unsafe extern "C" fn(self_: *mut MaitilsPlugin) -> bool>,
    pub stop: Option<unsafe extern "C" fn(self_: *mut MaitilsPlugin)>,
    pub destroy: Option<unsafe extern "C" fn(self_: *mut MaitilsPlugin)>,
    pub get_extension: Option<
        unsafe extern "C" fn(self_: *const MaitilsPlugin, cap_id: *const c_char) -> *const c_void,
    >,
}

/// Factory interface exported under [`CAP_PLUGIN_FACTORY_V1`].
#[repr(C)]
pub struct MaitilsPluginFactoryV1 {
    pub struct_size: u32,
    pub get_manifest_json: Option<unsafe extern "C" fn() -> MaitilsOwnedBuffer>,
    pub create_plugin: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            ext: *const MaitilsExtHeader,
        ) -> *mut MaitilsPlugin,
    >,
}

/// Single entry-point table returned by `maitils_plugin_entry()`.
#[repr(C)]
pub struct MaitilsPluginEntry {
    pub struct_size: u32,
    pub abi_major: u32,
    pub abi_minor: u32,
    pub get_factory: Option<unsafe extern "C" fn(factory_id: *const c_char) -> *const c_void>,
}

/// Declarative UI extension (`maitils.plugin.ui.declarative/1`).
#[repr(C)]
pub struct MaitilsPluginDeclarativeUiV1 {
    pub struct_size: u32,
    pub render_ui: Option<
        unsafe extern "C" fn(
            self_: *mut MaitilsPlugin,
            context_json: MaitilsByteSlice,
            ext: *const MaitilsExtHeader,
        ) -> MaitilsOwnedBuffer,
    >,
    pub handle_event: Option<
        unsafe extern "C" fn(
            self_: *mut MaitilsPlugin,
            context_json: MaitilsByteSlice,
            event_json: MaitilsByteSlice,
            ext: *const MaitilsExtHeader,
        ) -> MaitilsOwnedBuffer,
    >,
}

/// Optional lazy topic-interest callback (`maitils.plugin.bus.interest/1`).
#[repr(C)]
pub struct MaitilsPluginBusInterestV1 {
    pub struct_size: u32,
    pub on_topic_interest: Option<
        unsafe extern "C" fn(
            self_: *mut MaitilsPlugin,
            topic: *const c_char,
            subscriber_count: u32,
        ),
    >,
}

// Neutral Dynamic PluginBus callback signatures.
pub type MaitilsBusEventFn = unsafe extern "C" fn(
    topic: *const c_char,
    payload: MaitilsByteSlice,
    content_type: *const c_char,
    ext: *const MaitilsExtHeader,
    user_data: *mut c_void,
);

/// Callback invoked by an RPC handler to deliver its response.
///
/// # Safety / Lifetime
/// `reply_fn` and `reply_ctx` are only guaranteed valid **synchronously** for the duration
/// of the [`MaitilsBusRpcFn`] invocation. Handlers MUST NOT store `reply_ctx` or invoke
/// `reply_fn` asynchronously after returning.
pub type MaitilsBusReplyFn = unsafe extern "C" fn(
    ok: bool,
    payload: MaitilsByteSlice,
    content_type: *const c_char,
    error_utf8: *const c_char,
    user_data: *mut c_void,
);

/// Dynamic RPC handler signature (`M-06`).
///
/// # Safety / Lifetime
/// Callers MUST invoke `reply_fn` synchronously before returning (at most once).
pub type MaitilsBusRpcFn = unsafe extern "C" fn(
    endpoint: *const c_char,
    req: MaitilsByteSlice,
    content_type: *const c_char,
    ext: *const MaitilsExtHeader,
    reply_fn: Option<MaitilsBusReplyFn>,
    reply_ctx: *mut c_void,
    user_data: *mut c_void,
);

pub type MaitilsBusDiscoverFn = unsafe extern "C" fn(
    contract_type: *const c_char,
    entry_id: *const c_char,
    owner_id: *const c_char,
    descriptor_json: MaitilsByteSlice,
    user_data: *mut c_void,
);

pub type MaitilsBusInterestFn = unsafe extern "C" fn(
    topic: *const c_char,
    subscriber_count: u32,
    user_data: *mut c_void,
);

pub type MaitilsBusTopologyFn = unsafe extern "C" fn(user_data: *mut c_void);

/// Plugin-scoped Neutral PluginBus interface (`maitils.host.bus/1`).
#[repr(C)]
pub struct MaitilsHostBusV1 {
    pub struct_size: u32,
    pub subscribe: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            topic_pattern: *const c_char,
            cb: Option<MaitilsBusEventFn>,
            user_data: *mut c_void,
        ) -> u64,
    >,
    pub unsubscribe: Option<unsafe extern "C" fn(host: *const MaitilsHost, sub_id: u64)>,
    pub publish: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            topic: *const c_char,
            payload: MaitilsByteSlice,
            content_type: *const c_char,
            ext: *const MaitilsExtHeader,
        ) -> bool,
    >,
    pub subscriber_count:
        Option<unsafe extern "C" fn(host: *const MaitilsHost, topic: *const c_char) -> u32>,
    pub register_rpc: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            endpoint: *const c_char,
            cb: Option<MaitilsBusRpcFn>,
            user_data: *mut c_void,
        ) -> bool,
    >,
    pub unregister_rpc:
        Option<unsafe extern "C" fn(host: *const MaitilsHost, endpoint: *const c_char)>,
    pub call_rpc: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            endpoint: *const c_char,
            req: MaitilsByteSlice,
            content_type: *const c_char,
            reply_fn: Option<MaitilsBusReplyFn>,
            reply_ctx: *mut c_void,
            ext: *const MaitilsExtHeader,
        ) -> bool,
    >,
    pub advertise_contract: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            contract_type: *const c_char,
            entry_id: *const c_char,
            descriptor_json: MaitilsByteSlice,
        ) -> bool,
    >,
    pub withdraw_contract: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            contract_type: *const c_char,
            entry_id: *const c_char,
        ),
    >,
    pub discover_contracts: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            contract_type: *const c_char,
            cb: Option<MaitilsBusDiscoverFn>,
            user_data: *mut c_void,
        ),
    >,
    pub watch_interest: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            topic_prefix: *const c_char,
            cb: Option<MaitilsBusInterestFn>,
            user_data: *mut c_void,
        ) -> u64,
    >,
    pub unwatch_interest: Option<unsafe extern "C" fn(host: *const MaitilsHost, watch_id: u64)>,
}

/// Plugin-scoped TOML config access (`maitils.host.config/1`).
#[repr(C)]
pub struct MaitilsHostConfigV1 {
    pub struct_size: u32,
    pub read_config_json:
        Option<unsafe extern "C" fn(host: *const MaitilsHost) -> MaitilsOwnedBuffer>,
    pub write_config_json: Option<
        unsafe extern "C" fn(
            host: *const MaitilsHost,
            config_json: MaitilsByteSlice,
        ) -> MaitilsOwnedBuffer,
    >,
}

/// Host UI capability query (`maitils.host.ui.caps/1`).
#[repr(C)]
pub struct MaitilsHostUiCapsV1 {
    pub struct_size: u32,
    pub supports_kind:
        Option<unsafe extern "C" fn(host: *const MaitilsHost, kind_id: *const c_char) -> bool>,
}

/// Function signature for the single exported plugin library symbol `maitils_plugin_entry`.
pub type MaitilsPluginEntryFn = unsafe extern "C" fn() -> *const MaitilsPluginEntry;

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    #[test]
    fn struct_size_is_at_offset_zero_for_all_versioned_structs() {
        assert_eq!(offset_of!(MaitilsHost, struct_size), 0);
        assert_eq!(offset_of!(MaitilsPlugin, struct_size), 0);
        assert_eq!(offset_of!(MaitilsPluginFactoryV1, struct_size), 0);
        assert_eq!(offset_of!(MaitilsPluginEntry, struct_size), 0);
        assert_eq!(offset_of!(MaitilsPluginDeclarativeUiV1, struct_size), 0);
        assert_eq!(offset_of!(MaitilsPluginBusInterestV1, struct_size), 0);
        assert_eq!(offset_of!(MaitilsHostBusV1, struct_size), 0);
        assert_eq!(offset_of!(MaitilsHostConfigV1, struct_size), 0);
        assert_eq!(offset_of!(MaitilsHostUiCapsV1, struct_size), 0);
        assert!(size_of::<MaitilsExtHeader>() >= 24);
        assert!(size_of::<MaitilsOwnedBuffer>() >= 24);
    }

    #[test]
    fn fnv1a_matches_standard_test_vectors() {
        assert_eq!(fnv1a_64(b""), 0xcbf2_9ce4_8422_2325);
        assert_eq!(fnv1a_64(b"a"), 0xaf63_dc4c_8601_ec8c);
        assert_eq!(fnv1a_64(b"foobar"), 0x8594_4171_f739_67e8);
        assert_ne!(
            fnv1a_64(b"maitils.ext.a/1"),
            fnv1a_64(b"maitils.ext.b/1")
        );
    }

    #[test]
    fn owned_buffer_round_trips_and_handles_empty() {
        let empty = MaitilsOwnedBuffer::empty();
        assert!(empty.ptr.is_null());
        assert_eq!(empty.len, 0);
        assert!(unsafe { empty.into_vec() }.is_empty());

        let buf = MaitilsOwnedBuffer::from_string("{\"ok\":true}".into());
        assert!(!buf.ptr.is_null());
        assert_eq!(buf.len, 11);
        assert_eq!(unsafe { buf.into_string_lossy() }, "{\"ok\":true}");
    }

    #[test]
    fn ext_chain_skips_optional_unknown_and_rejects_must_understand() {
        let opt_node = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.optional/1"),
            struct_size: size_of::<MaitilsExtHeader>() as u32,
            flags: 0,
            next: ptr::null(),
        };
        let known_node = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.known/1"),
            struct_size: size_of::<MaitilsExtHeader>() as u32,
            flags: MAITILS_EXT_FLAG_MUST_UNDERSTAND,
            next: &opt_node,
        };
        let mut seen = Vec::new();
        let res = unsafe {
            walk_ext_chain(&known_node, |hdr| {
                seen.push(hdr.type_id);
                hdr.type_id == fnv1a_64(b"demo.known/1")
            })
        };
        assert_eq!(res, Ok(()));
        assert_eq!(seen.len(), 2);

        let must_unknown = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.required_unknown/1"),
            struct_size: size_of::<MaitilsExtHeader>() as u32,
            flags: MAITILS_EXT_FLAG_MUST_UNDERSTAND,
            next: &opt_node,
        };
        let err = unsafe { walk_ext_chain(&must_unknown, |_| false) };
        assert_eq!(err, Err(fnv1a_64(b"demo.required_unknown/1")));
    }

    #[test]
    fn ext_chain_rejects_cycles_and_truncated_struct_size() {
        let mut a = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.a/1"),
            struct_size: size_of::<MaitilsExtHeader>() as u32,
            flags: 0,
            next: ptr::null(),
        };
        let b = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.b/1"),
            struct_size: size_of::<MaitilsExtHeader>() as u32,
            flags: 0,
            next: &a,
        };
        a.next = &b;

        let cyc_err = unsafe { walk_ext_chain(&a, |_| true) };
        assert_eq!(cyc_err, Err(MAITILS_EXT_ERR_INVALID_CHAIN));

        let truncated = MaitilsExtHeader {
            type_id: fnv1a_64(b"demo.trunc/1"),
            struct_size: 4,
            flags: 0,
            next: ptr::null(),
        };
        let trunc_err = unsafe { walk_ext_chain(&truncated, |_| true) };
        assert_eq!(trunc_err, Err(MAITILS_EXT_ERR_INVALID_CHAIN));
    }
}
