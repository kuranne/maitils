//! Domain-agnostic Neutral PluginBus for pub/sub, RPC, and dynamic contract discovery.
//!
//! Core has zero knowledge of plugin-specific domains (automation, workspace overrides, etc.).
//! Plugins and native OS shells communicate exclusively through:
//! - Topic pub/sub (`subscribe` / `publish` with lazy interest counts)
//! - Dynamic RPC (`register_rpc` / `call_rpc` with raw byte slices and `content_type`)
//! - Contract registry (`advertise_contract` / `discover_contracts`)
//!
//! Deadlock guarantee: the internal `Mutex<BusState>` is NEVER held while invoking any callback.

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap};
use std::ffi::{c_char, c_void, CStr, CString};
use std::mem::size_of;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::Duration;

/// Upper bound for `unregister_owner` waiting on other threads' in-flight callbacks.
pub const UNREGISTER_DRAIN_TIMEOUT: Duration = Duration::from_secs(5);

thread_local! {
    /// Tracks active bus callback owners on the current thread so re-entrant
    /// `unregister_owner` calls never wait on themselves.
    static ACTIVE_BUS_OWNERS: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

fn active_owner_depth(owner_id: &str) -> usize {
    ACTIVE_BUS_OWNERS.with(|cell| cell.borrow().iter().filter(|id| id.as_str() == owner_id).count())
}

struct InFlightGuard<'a> {
    bus: &'a NeutralPluginBus,
    owner_id: String,
    active_on_thread: bool,
}

impl<'a> InFlightGuard<'a> {
    /// Must only be constructed after `state.in_flight[owner_id]` has been incremented under lock.
    fn new(bus: &'a NeutralPluginBus, owner_id: String) -> Self {
        ACTIVE_BUS_OWNERS.with(|cell| cell.borrow_mut().push(owner_id.clone()));
        Self {
            bus,
            owner_id,
            active_on_thread: true,
        }
    }
}

impl Drop for InFlightGuard<'_> {
    fn drop(&mut self) {
        if self.active_on_thread {
            ACTIVE_BUS_OWNERS.with(|cell| {
                let mut stack = cell.borrow_mut();
                if let Some(pos) = stack.iter().rposition(|id| id == &self.owner_id) {
                    stack.remove(pos);
                }
            });
            self.active_on_thread = false;
        }
        let mut state = self.bus.state.lock().unwrap_or_else(|e| e.into_inner());
        let notify = if let Some(count) = state.in_flight.get_mut(&self.owner_id) {
            if *count <= 1 {
                state.in_flight.remove(&self.owner_id);
                true
            } else {
                *count -= 1;
                false
            }
        } else {
            false
        };
        if notify {
            self.bus.drain_cv.notify_all();
        }
    }
}

use maitils_abi::{
    MaitilsBusDiscoverFn, MaitilsBusEventFn, MaitilsBusInterestFn, MaitilsBusReplyFn,
    MaitilsBusRpcFn, MaitilsBusTopologyFn, MaitilsByteSlice, MaitilsExtHeader, MaitilsHost,
    MaitilsHostBusV1, MaitilsHostConfigV1, MaitilsHostUiCapsV1, MaitilsOwnedBuffer,
    CAP_HOST_BUS_V1, CAP_HOST_CONFIG_V1, CAP_HOST_UI_CAPS_V1, MAITILS_ABI_MINOR,
};

/// Verified caller identity attached to every bound `MaitilsHost` or bus operation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BusParticipant {
    /// `"host"` for the trusted native host shell, or `<author>/<plugin>` for loaded plugins.
    pub owner_id: String,
    /// When `true` (via manifest permission `"bus.publish_any"`), allows publishing outside `<owner_id>.`.
    pub allow_publish_any: bool,
}

impl BusParticipant {
    /// Returns the trusted host participant identity.
    pub fn host() -> Self {
        Self {
            owner_id: "host".to_string(),
            allow_publish_any: true,
        }
    }

    /// Returns a scoped plugin participant identity.
    pub fn plugin(plugin_id: impl Into<String>, allow_publish_any: bool) -> Self {
        Self {
            owner_id: plugin_id.into(),
            allow_publish_any,
        }
    }

    fn is_host(&self) -> bool {
        self.owner_id == "host"
    }

    fn owns_id(&self, id: &str) -> bool {
        if self.is_host() {
            return true;
        }
        id.strip_prefix(&self.owner_id)
            .is_some_and(|rest| rest.starts_with('.') && rest.len() > 1)
    }
}

/// Validates a bus identifier (topic, pattern, endpoint, or entry ID).
pub fn is_valid_bus_identifier(raw: &str, allow_wildcard: bool) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 256 || trimmed != raw {
        return false;
    }
    if trimmed.contains('\0') || trimmed.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return false;
    }
    if allow_wildcard {
        if let Some(prefix) = trimmed.strip_suffix(".*") {
            return !prefix.is_empty() && !prefix.contains('*');
        }
        if trimmed == "*" {
            return true;
        }
    }
    !trimmed.contains('*')
}

/// Validates a versioned contract type identifier (e.g. `"kuranne/automation.action/1"`).
pub fn is_valid_contract_type(raw: &str) -> bool {
    if raw.is_empty() || raw.len() > 128 || raw.contains("..") {
        return false;
    }
    raw.bytes().all(|b| {
        b.is_ascii_lowercase()
            || b.is_ascii_digit()
            || matches!(b, b'.' | b'-' | b'_' | b'/')
    })
}

/// Returns `true` when `pattern` matches `topic` (exact, `"*"`, or `"<prefix>.*"`).
pub fn topic_matches(pattern: &str, topic: &str) -> bool {
    if pattern == "*" || pattern == topic {
        return true;
    }
    if let Some(prefix) = pattern.strip_suffix(".*") {
        return topic == prefix
            || topic
                .strip_prefix(prefix)
                .is_some_and(|rest| rest.starts_with('.'));
    }
    false
}

/// Rust-friendly RPC response delivered to callers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BusRpcReply {
    Ok {
        payload: Vec<u8>,
        content_type: String,
    },
    Err(String),
}

/// Owned copy of a contract entry returned by [`NeutralPluginBus::discover_contracts`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoveredContract {
    pub contract_type: String,
    pub entry_id: String,
    pub owner_id: String,
    pub descriptor_json: Vec<u8>,
}

/// Event callback closure invoked on matching bus publications.
pub type EventHandler = Arc<
    dyn Fn(&str, &[u8], &str, *const MaitilsExtHeader) + Send + Sync,
>;

/// RPC handler closure invoked on matching endpoint requests.
pub type RpcHandler = Arc<
    dyn Fn(&str, &[u8], &str, *const MaitilsExtHeader) -> BusRpcReply + Send + Sync,
>;

/// Topic interest callback invoked when subscriber count changes for a watched prefix.
pub type InterestHandler = Arc<dyn Fn(&str, u32) + Send + Sync>;

/// Topology change callback invoked when contracts or owners change.
pub type TopologyHandler = Arc<dyn Fn() + Send + Sync>;

struct Subscription {
    owner_id: String,
    pattern: String,
    passive: bool,
    handler: EventHandler,
}

struct RpcEntry {
    owner_id: String,
    handler: RpcHandler,
}

struct InterestWatcher {
    owner_id: String,
    topic_prefix: String,
    last_count: u32,
    handler: InterestHandler,
}

struct TopologyWatcher {
    owner_id: String,
    handler: TopologyHandler,
}

struct ContractRecord {
    owner_id: String,
    descriptor_json: Vec<u8>,
}

#[derive(Default)]
struct BusState {
    next_id: u64,
    subscriptions: BTreeMap<u64, Subscription>,
    rpcs: BTreeMap<String, RpcEntry>,
    contracts: BTreeMap<(String, String), ContractRecord>,
    interest_watchers: BTreeMap<u64, InterestWatcher>,
    topology_watchers: BTreeMap<u64, TopologyWatcher>,
    /// Active callbacks executing per owner ID (drained by `unregister_owner` before `dlclose`).
    in_flight: BTreeMap<String, usize>,
}

impl BusState {
    fn alloc_id(&mut self) -> u64 {
        self.next_id = self.next_id.wrapping_add(1).max(1);
        self.next_id
    }

    fn bump_in_flight(&mut self, owner_id: &str) {
        *self.in_flight.entry(owner_id.to_string()).or_insert(0) += 1;
    }

    fn count_subscribers_for(&self, topic: &str) -> u32 {
        let mut count: u32 = 0;
        for sub in self.subscriptions.values() {
            if topic_matches(&sub.pattern, topic) {
                count = count.saturating_add(1);
            }
        }
        count
    }

    fn collect_interest_changes(&mut self) -> Vec<(String, InterestHandler, String, u32)> {
        let mut pending = Vec::new();
        for watcher in self.interest_watchers.values_mut() {
            let new_count = self
                .subscriptions
                .values()
                .filter(|sub| {
                    !sub.passive
                        && (topic_matches(&sub.pattern, &watcher.topic_prefix)
                            || topic_matches(&watcher.topic_prefix, &sub.pattern))
                })
                .count() as u32;
            if new_count != watcher.last_count {
                watcher.last_count = new_count;
                pending.push((
                    watcher.owner_id.clone(),
                    Arc::clone(&watcher.handler),
                    watcher.topic_prefix.clone(),
                    new_count,
                ));
            }
        }
        for (owner_id, _, _, _) in &pending {
            self.bump_in_flight(owner_id);
        }
        pending
    }

    fn collect_topology_handlers(&mut self) -> Vec<(String, TopologyHandler)> {
        let pending: Vec<(String, TopologyHandler)> = self
            .topology_watchers
            .values()
            .map(|w| (w.owner_id.clone(), Arc::clone(&w.handler)))
            .collect();
        for (owner_id, _) in &pending {
            self.bump_in_flight(owner_id);
        }
        pending
    }
}

/// Thread-safe, domain-agnostic message bus shared by Rust core, plugins, and native OS shells.
#[derive(Default)]
pub struct NeutralPluginBus {
    state: Mutex<BusState>,
    drain_cv: Condvar,
}

impl NeutralPluginBus {
    /// Creates an empty bus with no subscriptions, RPC handlers, or contracts.
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn dispatch_interest(&self, updates: Vec<(String, InterestHandler, String, u32)>) {
        // Pre-wrap every entry in an RAII guard so a panic in one callback still releases all counts.
        let guarded: Vec<_> = updates
            .into_iter()
            .map(|(owner, cb, topic, count)| (InFlightGuard::new(self, owner), cb, topic, count))
            .collect();
        for (guard, cb, topic, count) in guarded {
            cb(&topic, count);
            drop(guard);
        }
    }

    fn dispatch_topology(&self, handlers: Vec<(String, TopologyHandler)>) {
        let guarded: Vec<_> = handlers
            .into_iter()
            .map(|(owner, cb)| (InFlightGuard::new(self, owner), cb))
            .collect();
        for (guard, cb) in guarded {
            cb();
            drop(guard);
        }
    }

    /// Registers a subscription pattern (`<exact>` or `<prefix>.*` or `*`).
    pub fn subscribe(
        &self,
        participant: &BusParticipant,
        pattern: &str,
        handler: EventHandler,
    ) -> Result<u64, String> {
        self.subscribe_inner(participant, pattern, false, handler)
    }

    /// Registers a passive observer subscription (e.g. `"*"` debugger) that receives matching
    /// events without inflating lazy `watch_interest` subscriber counts (`L-01`).
    pub fn subscribe_passive(
        &self,
        participant: &BusParticipant,
        pattern: &str,
        handler: EventHandler,
    ) -> Result<u64, String> {
        self.subscribe_inner(participant, pattern, true, handler)
    }

    fn subscribe_inner(
        &self,
        participant: &BusParticipant,
        pattern: &str,
        passive: bool,
        handler: EventHandler,
    ) -> Result<u64, String> {
        if !is_valid_bus_identifier(pattern, true) {
            return Err(format!("Invalid bus topic pattern: {pattern:?}"));
        }
        let (sub_id, interest_updates) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let id = state.alloc_id();
            state.subscriptions.insert(
                id,
                Subscription {
                    owner_id: participant.owner_id.clone(),
                    pattern: pattern.to_string(),
                    passive,
                    handler,
                },
            );
            let updates = if passive {
                Vec::new()
            } else {
                state.collect_interest_changes()
            };
            (id, updates)
        };
        self.dispatch_interest(interest_updates);
        Ok(sub_id)
    }

    /// Removes a subscription if it belongs to `participant` (or `host`).
    pub fn unsubscribe(&self, participant: &BusParticipant, sub_id: u64) {
        let interest_updates = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let can_remove = state
                .subscriptions
                .get(&sub_id)
                .is_some_and(|sub| participant.is_host() || sub.owner_id == participant.owner_id);
            if !can_remove {
                return;
            }
            state.subscriptions.remove(&sub_id);
            state.collect_interest_changes()
        };
        self.dispatch_interest(interest_updates);
    }

    /// Publishes an event payload to all matching subscribers outside the bus lock.
    pub fn publish(
        &self,
        participant: &BusParticipant,
        topic: &str,
        payload: &[u8],
        content_type: &str,
        ext: *const MaitilsExtHeader,
    ) -> Result<(), String> {
        if !is_valid_bus_identifier(topic, false) {
            return Err(format!("Invalid bus topic: {topic:?}"));
        }
        if !participant.allow_publish_any && !participant.owns_id(topic) {
            return Err(format!(
                "Participant '{}' cannot publish topic '{topic}' without bus.publish_any permission",
                participant.owner_id
            ));
        }
        let ct = if content_type.is_empty() {
            "application/json"
        } else {
            content_type
        };
        let handlers: Vec<(InFlightGuard<'_>, EventHandler)> = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let raw: Vec<(String, EventHandler)> = state
                .subscriptions
                .values()
                .filter(|sub| topic_matches(&sub.pattern, topic))
                .map(|sub| (sub.owner_id.clone(), Arc::clone(&sub.handler)))
                .collect();
            for (owner_id, _) in &raw {
                state.bump_in_flight(owner_id);
            }
            raw.into_iter()
                .map(|(owner_id, handler)| (InFlightGuard::new(self, owner_id), handler))
                .collect()
        };
        for (guard, handler) in handlers {
            handler(topic, payload, ct, ext);
            drop(guard);
        }
        Ok(())
    }

    /// Returns the active subscriber count matching `topic`.
    pub fn subscriber_count(&self, topic: &str) -> u32 {
        if !is_valid_bus_identifier(topic, false) {
            return 0;
        }
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.count_subscribers_for(topic)
    }

    /// Registers a lazy interest watcher fired whenever subscriber count changes for `topic_prefix`.
    pub fn watch_interest(
        &self,
        participant: &BusParticipant,
        topic_prefix: &str,
        handler: InterestHandler,
    ) -> Result<u64, String> {
        if !is_valid_bus_identifier(topic_prefix, true) {
            return Err(format!("Invalid interest topic prefix: {topic_prefix:?}"));
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let id = state.alloc_id();
        let initial_count = state
            .subscriptions
            .values()
            .filter(|sub| {
                !sub.passive
                    && (topic_matches(&sub.pattern, topic_prefix)
                        || topic_matches(topic_prefix, &sub.pattern))
            })
            .count() as u32;
        state.interest_watchers.insert(
            id,
            InterestWatcher {
                owner_id: participant.owner_id.clone(),
                topic_prefix: topic_prefix.to_string(),
                last_count: initial_count,
                handler,
            },
        );
        Ok(id)
    }

    /// Removes an interest watcher owned by `participant` (or `host`).
    pub fn unwatch_interest(&self, participant: &BusParticipant, watch_id: u64) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let can_remove = state
            .interest_watchers
            .get(&watch_id)
            .is_some_and(|w| participant.is_host() || w.owner_id == participant.owner_id);
        if can_remove {
            state.interest_watchers.remove(&watch_id);
        }
    }

    /// Registers a topology change watcher fired when contracts or owners change.
    pub fn watch_topology(
        &self,
        participant: &BusParticipant,
        handler: TopologyHandler,
    ) -> u64 {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let id = state.alloc_id();
        state.topology_watchers.insert(
            id,
            TopologyWatcher {
                owner_id: participant.owner_id.clone(),
                handler,
            },
        );
        id
    }

    /// Removes a topology watcher owned by `participant` (or `host`).
    pub fn unwatch_topology(&self, participant: &BusParticipant, watch_id: u64) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let can_remove = state
            .topology_watchers
            .get(&watch_id)
            .is_some_and(|w| participant.is_host() || w.owner_id == participant.owner_id);
        if can_remove {
            state.topology_watchers.remove(&watch_id);
        }
    }

    /// Registers an RPC handler strictly under `participant`'s namespace (or any if `host`).
    pub fn register_rpc(
        &self,
        participant: &BusParticipant,
        endpoint: &str,
        handler: RpcHandler,
    ) -> Result<(), String> {
        if !is_valid_bus_identifier(endpoint, false) {
            return Err(format!("Invalid RPC endpoint: {endpoint:?}"));
        }
        if !participant.owns_id(endpoint) {
            return Err(format!(
                "Participant '{}' cannot register RPC endpoint '{endpoint}'",
                participant.owner_id
            ));
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = state.rpcs.get(endpoint) {
            if !participant.is_host() && existing.owner_id != participant.owner_id {
                return Err(format!(
                    "RPC endpoint '{endpoint}' is already owned by '{}'",
                    existing.owner_id
                ));
            }
        }
        state.rpcs.insert(
            endpoint.to_string(),
            RpcEntry {
                owner_id: participant.owner_id.clone(),
                handler,
            },
        );
        Ok(())
    }

    /// Unregisters an RPC endpoint if owned by `participant` (or `host`).
    pub fn unregister_rpc(&self, participant: &BusParticipant, endpoint: &str) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let can_remove = state
            .rpcs
            .get(endpoint)
            .is_some_and(|entry| participant.is_host() || entry.owner_id == participant.owner_id);
        if can_remove {
            state.rpcs.remove(endpoint);
        }
    }

    /// Invokes a registered RPC handler outside the bus lock.
    pub fn call_rpc(
        &self,
        endpoint: &str,
        req: &[u8],
        content_type: &str,
        ext: *const MaitilsExtHeader,
    ) -> BusRpcReply {
        if !is_valid_bus_identifier(endpoint, false) {
            return BusRpcReply::Err(format!("Invalid RPC endpoint: {endpoint:?}"));
        }
        let (guard, handler) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let Some((owner_id, handler)) = state
                .rpcs
                .get(endpoint)
                .map(|entry| (entry.owner_id.clone(), Arc::clone(&entry.handler)))
            else {
                return BusRpcReply::Err(format!("RPC endpoint not found: {endpoint}"));
            };
            state.bump_in_flight(&owner_id);
            (InFlightGuard::new(self, owner_id), handler)
        };
        let ct = if content_type.is_empty() {
            "application/json"
        } else {
            content_type
        };
        let reply = handler(endpoint, req, ct, ext);
        drop(guard);
        reply
    }

    /// Advertises a generic contract entry (`entry_id` strictly scoped to `participant`).
    pub fn advertise_contract(
        &self,
        participant: &BusParticipant,
        contract_type: &str,
        entry_id: &str,
        descriptor_json: &[u8],
    ) -> Result<(), String> {
        if !is_valid_contract_type(contract_type) {
            return Err(format!("Invalid contract_type: {contract_type:?}"));
        }
        if !is_valid_bus_identifier(entry_id, false) {
            return Err(format!("Invalid contract entry_id: {entry_id:?}"));
        }
        if !participant.owns_id(entry_id) {
            return Err(format!(
                "Participant '{}' cannot advertise contract entry '{entry_id}'",
                participant.owner_id
            ));
        }
        let topology_handlers = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let key = (contract_type.to_string(), entry_id.to_string());
            if let Some(existing) = state.contracts.get(&key) {
                if !participant.is_host() && existing.owner_id != participant.owner_id {
                    return Err(format!(
                        "Contract entry '{entry_id}' under '{contract_type}' is already owned by '{}'",
                        existing.owner_id
                    ));
                }
            }
            state.contracts.insert(
                key,
                ContractRecord {
                    owner_id: participant.owner_id.clone(),
                    descriptor_json: descriptor_json.to_vec(),
                },
            );
            state.collect_topology_handlers()
        };
        self.dispatch_topology(topology_handlers);
        Ok(())
    }

    /// Withdraws a contract entry owned by `participant` (or `host`).
    pub fn withdraw_contract(
        &self,
        participant: &BusParticipant,
        contract_type: &str,
        entry_id: &str,
    ) {
        let topology_handlers = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let key = (contract_type.to_string(), entry_id.to_string());
            let can_remove = state
                .contracts
                .get(&key)
                .is_some_and(|rec| participant.is_host() || rec.owner_id == participant.owner_id);
            if !can_remove {
                return;
            }
            state.contracts.remove(&key);
            state.collect_topology_handlers()
        };
        self.dispatch_topology(topology_handlers);
    }

    /// Lists all advertised contracts matching `contract_type` (or all when `contract_type` is empty/`"*"`).
    pub fn discover_contracts(&self, contract_type: &str) -> Vec<DiscoveredContract> {
        let match_all = contract_type.is_empty() || contract_type == "*";
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .contracts
            .iter()
            .filter(|((ct, _), _)| match_all || ct == contract_type)
            .map(|((ct, id), rec)| DiscoveredContract {
                contract_type: ct.clone(),
                entry_id: id.clone(),
                owner_id: rec.owner_id.clone(),
                descriptor_json: rec.descriptor_json.clone(),
            })
            .collect()
    }

    /// Atomically removes EVERY subscription, RPC endpoint, contract, interest watcher,
    /// and topology watcher owned by `owner_id`, then blocks until all in-flight callbacks
    /// owned by `owner_id` on other threads finish (MUST be called before `destroy`/`dlclose`).
    pub fn unregister_owner(&self, owner_id: &str) {
        if !self.unregister_owner_timeout(owner_id, UNREGISTER_DRAIN_TIMEOUT) {
            eprintln!(
                "maitils bus: timed out draining in-flight callbacks for `{owner_id}` (possible cross-owner wait cycle)"
            );
        }
    }

    /// Like `unregister_owner`, but bounds the drain wait. Returns `false` if callbacks of
    /// `owner_id` on other threads were still running at the deadline (e.g. two owners
    /// unregistering each other from inside their own callbacks). Callers MUST NOT `dlclose`
    /// the owner's library when this returns `false` (leak it instead).
    pub fn unregister_owner_timeout(&self, owner_id: &str, timeout: Duration) -> bool {
        let (interest_updates, topology_handlers, drained) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let prev_contracts = state.contracts.len();
            state.subscriptions.retain(|_, s| s.owner_id != owner_id);
            state.rpcs.retain(|_, r| r.owner_id != owner_id);
            state.contracts.retain(|_, c| c.owner_id != owner_id);
            state.interest_watchers.retain(|_, w| w.owner_id != owner_id);
            state.topology_watchers.retain(|_, w| w.owner_id != owner_id);
            let interest = state.collect_interest_changes();
            let topo = if state.contracts.len() != prev_contracts {
                state.collect_topology_handlers()
            } else {
                Vec::new()
            };

            let self_depth = active_owner_depth(owner_id);
            let (guard, _res) = self
                .drain_cv
                .wait_timeout_while(state, timeout, |s| {
                    s.in_flight.get(owner_id).copied().unwrap_or(0) > self_depth
                })
                .unwrap_or_else(|e| e.into_inner());
            state = guard;
            let drained = state.in_flight.get(owner_id).copied().unwrap_or(0) <= self_depth;
            drop(state);
            (interest, topo, drained)
        };
        self.dispatch_interest(interest_updates);
        self.dispatch_topology(topology_handlers);
        drained
    }
}

/* -------------------------------------------------------------------------- */
/* C-ABI Bound Host Context & Static Vtables                                  */
/* -------------------------------------------------------------------------- */

/// Optional config read/write callbacks supplied to a plugin via `maitils.host.config/1`.
pub struct BoundConfigHooks {
    pub read: Box<dyn Fn(&str) -> String + Send + Sync>,
    pub write: Box<dyn Fn(&str, &str) -> String + Send + Sync>,
}

/// Optional UI capability predicate supplied via `maitils.host.ui.caps/1`.
pub type UiCapsCheck = Box<dyn Fn(&str) -> bool + Send + Sync>;

/// Per-plugin context stored inside `MaitilsHost.host_data`.
pub struct BoundHostContext {
    pub bus: Arc<NeutralPluginBus>,
    pub participant: BusParticipant,
    pub config_hooks: Option<BoundConfigHooks>,
    pub ui_caps: Option<UiCapsCheck>,
}

impl BoundHostContext {
    /// Creates a `MaitilsHost` pointing at this context (caller keeps the `Box<BoundHostContext>` alive).
    pub fn as_raw_host(&mut self) -> MaitilsHost {
        MaitilsHost {
            struct_size: size_of::<MaitilsHost>() as u32,
            abi_minor: MAITILS_ABI_MINOR,
            host_data: self as *mut BoundHostContext as *mut c_void,
            get_extension: Some(host_get_extension),
        }
    }
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

unsafe fn bound_ctx<'a>(host: *const MaitilsHost) -> Option<&'a BoundHostContext> {
    if host.is_null() {
        return None;
    }
    let data = (*host).host_data as *const BoundHostContext;
    if data.is_null() {
        return None;
    }
    Some(&*data)
}

unsafe extern "C" fn host_get_extension(
    host: *const MaitilsHost,
    cap_id: *const c_char,
) -> *const c_void {
    let Ok(res) = catch_unwind(AssertUnwindSafe(|| {
        let ctx = bound_ctx(host)?;
        let cap = cstr_to_str(cap_id)?;
        match cap {
            CAP_HOST_BUS_V1 => Some(&HOST_BUS_VTABLE as *const MaitilsHostBusV1 as *const c_void),
            CAP_HOST_CONFIG_V1 if ctx.config_hooks.is_some() => {
                Some(&HOST_CONFIG_VTABLE as *const MaitilsHostConfigV1 as *const c_void)
            }
            CAP_HOST_UI_CAPS_V1 if ctx.ui_caps.is_some() => {
                Some(&HOST_UI_CAPS_VTABLE as *const MaitilsHostUiCapsV1 as *const c_void)
            }
            _ => None,
        }
    })) else {
        return ptr::null();
    };
    res.unwrap_or(ptr::null())
}

/// Helper wrapping a raw C event callback into a thread-safe `EventHandler`.
pub fn wrap_c_event_handler(cb: MaitilsBusEventFn, user_data: *mut c_void) -> EventHandler {
    let ud = user_data as usize;
    Arc::new(move |topic, payload, content_type, ext| {
        let c_topic = CString::new(topic.replace('\0', "")).unwrap_or_default();
        let c_ct = CString::new(content_type.replace('\0', "")).unwrap_or_default();
        let slice = MaitilsByteSlice::from_bytes(payload);
        unsafe {
            cb(c_topic.as_ptr(), slice, c_ct.as_ptr(), ext, ud as *mut c_void);
        }
    })
}

/// Heap-backed reply token registry eliminating stack-pointer UAF if a C RPC handler
/// invokes `reply_fn` asynchronously after returning or more than once (`M-06`).
fn pending_rpc_replies() -> &'static Mutex<HashMap<usize, Arc<Mutex<Option<BusRpcReply>>>>> {
    static REGISTRY: OnceLock<Mutex<HashMap<usize, Arc<Mutex<Option<BusRpcReply>>>>>> =
        OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

fn next_rpc_reply_token() -> usize {
    static NEXT_TOKEN: AtomicUsize = AtomicUsize::new(1);
    loop {
        let token = NEXT_TOKEN.fetch_add(1, AtomicOrdering::Relaxed);
        if token != 0 {
            return token;
        }
    }
}

struct PendingReplyGuard(usize);

impl Drop for PendingReplyGuard {
    fn drop(&mut self) {
        let mut map = pending_rpc_replies()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        map.remove(&self.0);
    }
}

/// Helper wrapping a raw C RPC callback into a thread-safe `RpcHandler`.
pub fn wrap_c_rpc_handler(cb: MaitilsBusRpcFn, user_data: *mut c_void) -> RpcHandler {
    let ud = user_data as usize;
    Arc::new(move |endpoint, req, content_type, ext| {
        unsafe extern "C" fn capture_reply(
            ok: bool,
            payload: MaitilsByteSlice,
            ct_ptr: *const c_char,
            err_ptr: *const c_char,
            reply_ctx: *mut c_void,
        ) {
            let token = reply_ctx as usize;
            if token == 0 {
                return;
            }
            let slot = {
                let map = pending_rpc_replies()
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                map.get(&token).map(Arc::clone)
            };
            let Some(slot) = slot else {
                // Late async reply after the handler already returned — ignore safely.
                return;
            };
            let mut guard = slot.lock().unwrap_or_else(|e| e.into_inner());
            if guard.is_some() {
                // Ignore duplicate replies, preserving the first reply.
                return;
            }
            if ok {
                let ct = cstr_to_str(ct_ptr).unwrap_or("application/json").to_string();
                *guard = Some(BusRpcReply::Ok {
                    payload: payload.as_bytes().to_vec(),
                    content_type: ct,
                });
            } else {
                let msg = cstr_to_str(err_ptr).unwrap_or("RPC error").to_string();
                *guard = Some(BusRpcReply::Err(msg));
            }
        }

        let token = next_rpc_reply_token();
        let slot: Arc<Mutex<Option<BusRpcReply>>> = Arc::new(Mutex::new(None));
        {
            let mut map = pending_rpc_replies()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            map.insert(token, Arc::clone(&slot));
        }
        let guard = PendingReplyGuard(token);

        let c_ep = CString::new(endpoint.replace('\0', "")).unwrap_or_default();
        let c_ct = CString::new(content_type.replace('\0', "")).unwrap_or_default();
        let slice = MaitilsByteSlice::from_bytes(req);
        unsafe {
            cb(
                c_ep.as_ptr(),
                slice,
                c_ct.as_ptr(),
                ext,
                Some(capture_reply),
                token as *mut c_void,
                ud as *mut c_void,
            );
        }
        drop(guard);
        let result = slot.lock().unwrap_or_else(|e| e.into_inner()).take();
        result.unwrap_or_else(|| BusRpcReply::Err("RPC handler did not invoke reply_fn".into()))
    })
}

/// Helper wrapping a raw C interest callback into a thread-safe `InterestHandler`.
pub fn wrap_c_interest_handler(cb: MaitilsBusInterestFn, user_data: *mut c_void) -> InterestHandler {
    let ud = user_data as usize;
    Arc::new(move |topic, count| {
        let c_topic = CString::new(topic.replace('\0', "")).unwrap_or_default();
        unsafe {
            cb(c_topic.as_ptr(), count, ud as *mut c_void);
        }
    })
}

/// Helper wrapping a raw C topology callback into a thread-safe `TopologyHandler`.
pub fn wrap_c_topology_handler(cb: MaitilsBusTopologyFn, user_data: *mut c_void) -> TopologyHandler {
    let ud = user_data as usize;
    Arc::new(move || unsafe {
        cb(ud as *mut c_void);
    })
}

/// Delivers a `BusRpcReply` to a C `MaitilsBusReplyFn` callback.
pub unsafe fn emit_c_reply(
    reply: BusRpcReply,
    reply_fn: Option<MaitilsBusReplyFn>,
    reply_ctx: *mut c_void,
) -> bool {
    let ok = matches!(reply, BusRpcReply::Ok { .. });
    if let Some(cb) = reply_fn {
        match reply {
            BusRpcReply::Ok {
                payload,
                content_type,
            } => {
                let c_ct = CString::new(content_type.replace('\0', "")).unwrap_or_default();
                cb(
                    true,
                    MaitilsByteSlice::from_bytes(&payload),
                    c_ct.as_ptr(),
                    ptr::null(),
                    reply_ctx,
                );
            }
            BusRpcReply::Err(err) => {
                let c_err = CString::new(err.replace('\0', "")).unwrap_or_default();
                cb(
                    false,
                    MaitilsByteSlice::empty(),
                    ptr::null(),
                    c_err.as_ptr(),
                    reply_ctx,
                );
            }
        }
    }
    ok
}

/// Invokes a C discovery visitor for every contract returned by `discover_contracts`.
pub unsafe fn visit_c_contracts(
    contracts: Vec<DiscoveredContract>,
    cb: Option<MaitilsBusDiscoverFn>,
    user_data: *mut c_void,
) {
    let Some(cb) = cb else { return };
    for entry in contracts {
        let c_type = CString::new(entry.contract_type.replace('\0', "")).unwrap_or_default();
        let c_id = CString::new(entry.entry_id.replace('\0', "")).unwrap_or_default();
        let c_owner = CString::new(entry.owner_id.replace('\0', "")).unwrap_or_default();
        cb(
            c_type.as_ptr(),
            c_id.as_ptr(),
            c_owner.as_ptr(),
            MaitilsByteSlice::from_bytes(&entry.descriptor_json),
            user_data,
        );
    }
}

unsafe extern "C" fn host_bus_subscribe(
    host: *const MaitilsHost,
    topic_pattern: *const c_char,
    cb: Option<MaitilsBusEventFn>,
    user_data: *mut c_void,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(pattern), Some(cb)) =
            (bound_ctx(host), cstr_to_str(topic_pattern), cb)
        else {
            return 0;
        };
        ctx.bus
            .subscribe(&ctx.participant, pattern, wrap_c_event_handler(cb, user_data))
            .unwrap_or(0)
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn host_bus_unsubscribe(host: *const MaitilsHost, sub_id: u64) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(ctx) = bound_ctx(host) {
            ctx.bus.unsubscribe(&ctx.participant, sub_id);
        }
    }));
}

unsafe extern "C" fn host_bus_publish(
    host: *const MaitilsHost,
    topic: *const c_char,
    payload: MaitilsByteSlice,
    content_type: *const c_char,
    ext: *const MaitilsExtHeader,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(topic)) = (bound_ctx(host), cstr_to_str(topic)) else {
            return false;
        };
        let ct = cstr_to_str(content_type).unwrap_or("application/json");
        ctx.bus
            .publish(&ctx.participant, topic, payload.as_bytes(), ct, ext)
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn host_bus_subscriber_count(
    host: *const MaitilsHost,
    topic: *const c_char,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(topic)) = (bound_ctx(host), cstr_to_str(topic)) else {
            return 0;
        };
        ctx.bus.subscriber_count(topic)
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn host_bus_register_rpc(
    host: *const MaitilsHost,
    endpoint: *const c_char,
    cb: Option<MaitilsBusRpcFn>,
    user_data: *mut c_void,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(endpoint), Some(cb)) = (bound_ctx(host), cstr_to_str(endpoint), cb)
        else {
            return false;
        };
        ctx.bus
            .register_rpc(&ctx.participant, endpoint, wrap_c_rpc_handler(cb, user_data))
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn host_bus_unregister_rpc(host: *const MaitilsHost, endpoint: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let (Some(ctx), Some(endpoint)) = (bound_ctx(host), cstr_to_str(endpoint)) {
            ctx.bus.unregister_rpc(&ctx.participant, endpoint);
        }
    }));
}

unsafe extern "C" fn host_bus_call_rpc(
    host: *const MaitilsHost,
    endpoint: *const c_char,
    req: MaitilsByteSlice,
    content_type: *const c_char,
    reply_fn: Option<MaitilsBusReplyFn>,
    reply_ctx: *mut c_void,
    ext: *const MaitilsExtHeader,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(endpoint)) = (bound_ctx(host), cstr_to_str(endpoint)) else {
            return false;
        };
        let ct = cstr_to_str(content_type).unwrap_or("application/json");
        let reply = ctx.bus.call_rpc(endpoint, req.as_bytes(), ct, ext);
        emit_c_reply(reply, reply_fn, reply_ctx)
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn host_bus_advertise_contract(
    host: *const MaitilsHost,
    contract_type: *const c_char,
    entry_id: *const c_char,
    descriptor_json: MaitilsByteSlice,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(ct), Some(id)) = (
            bound_ctx(host),
            cstr_to_str(contract_type),
            cstr_to_str(entry_id),
        ) else {
            return false;
        };
        ctx.bus
            .advertise_contract(&ctx.participant, ct, id, descriptor_json.as_bytes())
            .is_ok()
    }))
    .unwrap_or(false)
}

unsafe extern "C" fn host_bus_withdraw_contract(
    host: *const MaitilsHost,
    contract_type: *const c_char,
    entry_id: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let (Some(ctx), Some(ct), Some(id)) = (
            bound_ctx(host),
            cstr_to_str(contract_type),
            cstr_to_str(entry_id),
        ) {
            ctx.bus.withdraw_contract(&ctx.participant, ct, id);
        }
    }));
}

unsafe extern "C" fn host_bus_discover_contracts(
    host: *const MaitilsHost,
    contract_type: *const c_char,
    cb: Option<MaitilsBusDiscoverFn>,
    user_data: *mut c_void,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let Some(ctx) = bound_ctx(host) else { return };
        let ct = cstr_to_str(contract_type).unwrap_or("*");
        let found = ctx.bus.discover_contracts(ct);
        visit_c_contracts(found, cb, user_data);
    }));
}

unsafe extern "C" fn host_bus_watch_interest(
    host: *const MaitilsHost,
    topic_prefix: *const c_char,
    cb: Option<MaitilsBusInterestFn>,
    user_data: *mut c_void,
) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(prefix), Some(cb)) =
            (bound_ctx(host), cstr_to_str(topic_prefix), cb)
        else {
            return 0;
        };
        ctx.bus
            .watch_interest(&ctx.participant, prefix, wrap_c_interest_handler(cb, user_data))
            .unwrap_or(0)
    }))
    .unwrap_or(0)
}

unsafe extern "C" fn host_bus_unwatch_interest(host: *const MaitilsHost, watch_id: u64) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Some(ctx) = bound_ctx(host) {
            ctx.bus.unwatch_interest(&ctx.participant, watch_id);
        }
    }));
}

/// Static plugin-facing Neutral PluginBus vtable (`maitils.host.bus/1`).
pub static HOST_BUS_VTABLE: MaitilsHostBusV1 = MaitilsHostBusV1 {
    struct_size: size_of::<MaitilsHostBusV1>() as u32,
    subscribe: Some(host_bus_subscribe),
    unsubscribe: Some(host_bus_unsubscribe),
    publish: Some(host_bus_publish),
    subscriber_count: Some(host_bus_subscriber_count),
    register_rpc: Some(host_bus_register_rpc),
    unregister_rpc: Some(host_bus_unregister_rpc),
    call_rpc: Some(host_bus_call_rpc),
    advertise_contract: Some(host_bus_advertise_contract),
    withdraw_contract: Some(host_bus_withdraw_contract),
    discover_contracts: Some(host_bus_discover_contracts),
    watch_interest: Some(host_bus_watch_interest),
    unwatch_interest: Some(host_bus_unwatch_interest),
};

unsafe extern "C" fn host_config_read(host: *const MaitilsHost) -> MaitilsOwnedBuffer {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(ctx) = bound_ctx(host) else {
            return MaitilsOwnedBuffer::empty();
        };
        let Some(hooks) = &ctx.config_hooks else {
            return MaitilsOwnedBuffer::empty();
        };
        MaitilsOwnedBuffer::from_string((hooks.read)(&ctx.participant.owner_id))
    }))
    .unwrap_or_else(|_| MaitilsOwnedBuffer::empty())
}

unsafe extern "C" fn host_config_write(
    host: *const MaitilsHost,
    config_json: MaitilsByteSlice,
) -> MaitilsOwnedBuffer {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(ctx) = bound_ctx(host) else {
            return MaitilsOwnedBuffer::empty();
        };
        let Some(hooks) = &ctx.config_hooks else {
            return MaitilsOwnedBuffer::empty();
        };
        let text = String::from_utf8_lossy(config_json.as_bytes());
        MaitilsOwnedBuffer::from_string((hooks.write)(&ctx.participant.owner_id, &text))
    }))
    .unwrap_or_else(|_| MaitilsOwnedBuffer::empty())
}

/// Static plugin-facing config vtable (`maitils.host.config/1`).
pub static HOST_CONFIG_VTABLE: MaitilsHostConfigV1 = MaitilsHostConfigV1 {
    struct_size: size_of::<MaitilsHostConfigV1>() as u32,
    read_config_json: Some(host_config_read),
    write_config_json: Some(host_config_write),
};

unsafe extern "C" fn host_ui_caps_supports(
    host: *const MaitilsHost,
    kind_id: *const c_char,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let (Some(ctx), Some(kind)) = (bound_ctx(host), cstr_to_str(kind_id)) else {
            return false;
        };
        let Some(check) = &ctx.ui_caps else {
            return false;
        };
        check(kind)
    }))
    .unwrap_or(false)
}

/// Static host UI capability check vtable (`maitils.host.ui.caps/1`).
pub static HOST_UI_CAPS_VTABLE: MaitilsHostUiCapsV1 = MaitilsHostUiCapsV1 {
    struct_size: size_of::<MaitilsHostUiCapsV1>() as u32,
    supports_kind: Some(host_ui_caps_supports),
};

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    #[test]
    fn pub_sub_exact_wildcard_and_binary_payload() {
        let bus = NeutralPluginBus::new();
        let owner = BusParticipant::plugin("kuranne/ocr", false);
        let sub_owner = BusParticipant::plugin("kuranne/automation", false);

        let received: Arc<Mutex<Vec<(String, Vec<u8>, String)>>> = Default::default();
        let rec_clone = Arc::clone(&received);
        let sub_id = bus
            .subscribe(
                &sub_owner,
                "kuranne/ocr.*",
                Arc::new(move |topic, payload, ct, _| {
                    rec_clone
                        .lock()
                        .unwrap()
                        .push((topic.to_string(), payload.to_vec(), ct.to_string()));
                }),
            )
            .unwrap();

        let png = vec![0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a];
        bus.publish(&owner, "kuranne/ocr.captured", &png, "image/png", ptr::null())
            .unwrap();

        let items = received.lock().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].0, "kuranne/ocr.captured");
        assert_eq!(items[0].1, png);
        assert_eq!(items[0].2, "image/png");
        drop(items);

        bus.unsubscribe(&sub_owner, sub_id);
        assert_eq!(bus.subscriber_count("kuranne/ocr.captured"), 0);
    }

    #[test]
    fn enforces_scoped_ownership_and_publish_any_permission() {
        let bus = NeutralPluginBus::new();
        let restricted = BusParticipant::plugin("alice/demo", false);
        let privileged = BusParticipant::plugin("bob/bridge", true);

        // Restricted plugin cannot publish, register RPC, or advertise entry outside alice/demo.
        assert!(bus
            .publish(&restricted, "kuranne/audio.muted", b"{}", "application/json", ptr::null())
            .is_err());
        assert!(bus
            .register_rpc(
                &restricted,
                "kuranne/audio.set",
                Arc::new(|_, _, _, _| BusRpcReply::Err("no".into()))
            )
            .is_err());
        assert!(bus
            .advertise_contract(
                &restricted,
                "kuranne/automation.action/1",
                "kuranne/audio.set",
                b"{}"
            )
            .is_err());

        // Allowed inside own namespace (contract_type may reference another namespace).
        assert!(bus
            .advertise_contract(
                &restricted,
                "kuranne/automation.action/1",
                "alice/demo.ping",
                b"{\"label\":\"Ping\"}"
            )
            .is_ok());

        // Privileged plugin with bus.publish_any may publish cross-namespace topics.
        assert!(bus
            .publish(&privileged, "kuranne/audio.muted", b"true", "application/json", ptr::null())
            .is_ok());
    }

    #[test]
    fn reentrant_publish_does_not_deadlock() {
        let bus = NeutralPluginBus::new();
        let host = BusParticipant::host();
        let bus_clone = Arc::clone(&bus);
        let hits = Arc::new(AtomicU32::new(0));
        let hits_clone = Arc::clone(&hits);

        bus.subscribe(
            &host,
            "a.start",
            Arc::new(move |_, _, _, _| {
                hits_clone.fetch_add(1, Ordering::SeqCst);
                bus_clone
                    .publish(&BusParticipant::host(), "a.next", b"1", "text/plain", ptr::null())
                    .unwrap();
            }),
        )
        .unwrap();

        let hits2 = Arc::clone(&hits);
        bus.subscribe(
            &host,
            "a.next",
            Arc::new(move |_, _, _, _| {
                hits2.fetch_add(10, Ordering::SeqCst);
            }),
        )
        .unwrap();

        bus.publish(&host, "a.start", b"", "text/plain", ptr::null())
            .unwrap();
        assert_eq!(hits.load(Ordering::SeqCst), 11);
    }

    #[test]
    fn interest_tracking_and_owner_teardown() {
        let bus = NeutralPluginBus::new();
        let provider = BusParticipant::plugin("kuranne/audio", false);
        let consumer = BusParticipant::plugin("kuranne/automation", false);

        let seen: Arc<Mutex<Vec<u32>>> = Default::default();
        let seen_clone = Arc::clone(&seen);
        bus.watch_interest(
            &provider,
            "kuranne/audio.device_changed",
            Arc::new(move |_, count| seen_clone.lock().unwrap().push(count)),
        )
        .unwrap();

        let sub_id = bus
            .subscribe(
                &consumer,
                "kuranne/audio.device_changed",
                Arc::new(|_, _, _, _| {}),
            )
            .unwrap();
        assert_eq!(*seen.lock().unwrap(), vec![1]);

        bus.register_rpc(
            &provider,
            "kuranne/audio.mute",
            Arc::new(|_, _, _, _| BusRpcReply::Ok {
                payload: b"{\"muted\":true}".to_vec(),
                content_type: "application/json".into(),
            }),
        )
        .unwrap();
        bus.advertise_contract(
            &provider,
            "kuranne/automation.action/1",
            "kuranne/audio.mute",
            b"{}",
        )
        .unwrap();
        assert_eq!(bus.discover_contracts("kuranne/automation.action/1").len(), 1);

        // Unsubscribing drops interest count back to 0.
        bus.unsubscribe(&consumer, sub_id);
        assert_eq!(*seen.lock().unwrap(), vec![1, 0]);

        // Unregistering owner clears all contracts and RPC endpoints cleanly.
        bus.unregister_owner("kuranne/audio");
        assert!(bus.discover_contracts("kuranne/automation.action/1").is_empty());
        assert!(matches!(
            bus.call_rpc("kuranne/audio.mute", b"{}", "application/json", ptr::null()),
            BusRpcReply::Err(_)
        ));
    }

    #[test]
    fn c_abi_host_bus_vtable_round_trips_rpc() {
        unsafe extern "C" fn echo_rpc(
            _endpoint: *const c_char,
            req: MaitilsByteSlice,
            ct: *const c_char,
            _ext: *const MaitilsExtHeader,
            reply_fn: Option<MaitilsBusReplyFn>,
            reply_ctx: *mut c_void,
            _ud: *mut c_void,
        ) {
            if let Some(reply) = reply_fn {
                reply(true, req, ct, ptr::null(), reply_ctx);
            }
        }

        let bus = NeutralPluginBus::new();
        let mut ctx = BoundHostContext {
            bus,
            participant: BusParticipant::plugin("demo/echo", false),
            config_hooks: None,
            ui_caps: None,
        };
        let host = ctx.as_raw_host();
        let cap = CString::new(CAP_HOST_BUS_V1).unwrap();
        let vtable_ptr = unsafe { (host.get_extension.unwrap())(&host, cap.as_ptr()) }
            as *const MaitilsHostBusV1;
        assert!(!vtable_ptr.is_null());
        let vtable = unsafe { &*vtable_ptr };
        assert_eq!(vtable.struct_size, size_of::<MaitilsHostBusV1>() as u32);

        let ep = CString::new("demo/echo.ping").unwrap();
        let ok = unsafe { (vtable.register_rpc.unwrap())(&host, ep.as_ptr(), Some(echo_rpc), ptr::null_mut()) };
        assert!(ok);

        let reply = ctx.bus.call_rpc("demo/echo.ping", b"hello", "text/plain", ptr::null());
        assert_eq!(
            reply,
            BusRpcReply::Ok {
                payload: b"hello".to_vec(),
                content_type: "text/plain".into(),
            }
        );
    }

    #[test]
    fn unregister_owner_drains_in_flight_callbacks() {
        use std::sync::atomic::AtomicBool;
        use std::sync::Barrier;
        use std::thread;
        use std::time::Duration;

        let bus = NeutralPluginBus::new();
        let owner = BusParticipant::plugin("kuranne/drain", false);
        let entered = Arc::new(Barrier::new(2));
        let callback_done = Arc::new(AtomicBool::new(false));
        let unregister_done = Arc::new(AtomicBool::new(false));

        let entered_cb = Arc::clone(&entered);
        let done_cb = Arc::clone(&callback_done);
        bus.register_rpc(
            &owner,
            "kuranne/drain.slow",
            Arc::new(move |_, _, _, _| {
                entered_cb.wait();
                thread::sleep(Duration::from_millis(80));
                done_cb.store(true, Ordering::SeqCst);
                BusRpcReply::Ok {
                    payload: b"ok".to_vec(),
                    content_type: "text/plain".into(),
                }
            }),
        )
        .unwrap();

        let bus_rpc = Arc::clone(&bus);
        let rpc_handle = thread::spawn(move || {
            let reply = bus_rpc.call_rpc("kuranne/drain.slow", b"", "text/plain", ptr::null());
            assert!(matches!(reply, BusRpcReply::Ok { .. }));
        });

        // Wait until RPC handler is guaranteed in-flight.
        entered.wait();

        let bus_unreg = Arc::clone(&bus);
        let unreg_done = Arc::clone(&unregister_done);
        let cb_done_check = Arc::clone(&callback_done);
        let unreg_handle = thread::spawn(move || {
            bus_unreg.unregister_owner("kuranne/drain");
            // Must NOT return until the in-flight RPC callback has completed.
            assert!(cb_done_check.load(Ordering::SeqCst));
            unreg_done.store(true, Ordering::SeqCst);
        });

        thread::sleep(Duration::from_millis(20));
        assert!(!unregister_done.load(Ordering::SeqCst));

        rpc_handle.join().unwrap();
        unreg_handle.join().unwrap();
        assert!(callback_done.load(Ordering::SeqCst));
        assert!(unregister_done.load(Ordering::SeqCst));
    }

    #[test]
    fn unregister_owner_from_own_callback_does_not_deadlock() {
        let bus = NeutralPluginBus::new();
        let owner = BusParticipant::plugin("kuranne/self", false);
        let bus_cb = Arc::clone(&bus);
        bus.subscribe(
            &owner,
            "kuranne/self.go",
            Arc::new(move |_, _, _, _| {
                bus_cb.unregister_owner("kuranne/self");
            }),
        )
        .unwrap();

        bus.publish(&owner, "kuranne/self.go", b"", "text/plain", ptr::null())
            .unwrap();
        assert_eq!(bus.subscriber_count("kuranne/self.go"), 0);
    }

    #[test]
    fn unregister_owner_timeout_returns_false_when_callback_exceeds_deadline() {
        let bus = NeutralPluginBus::new();
        {
            let mut state = bus.state.lock().unwrap();
            state.bump_in_flight("kuranne/stuck");
        }
        assert!(!bus.unregister_owner_timeout("kuranne/stuck", Duration::from_millis(50)));

        // Once the stuck callback clears, unregister_owner_timeout succeeds promptly.
        {
            let mut state = bus.state.lock().unwrap();
            state.in_flight.remove("kuranne/stuck");
        }
        assert!(bus.unregister_owner_timeout("kuranne/stuck", Duration::from_millis(50)));
    }

    #[test]
    fn passive_wildcard_subscriber_does_not_inflate_lazy_interest() {
        let bus = NeutralPluginBus::new();
        let producer = BusParticipant::plugin("kuranne/audio", false);
        let observer = BusParticipant::host();
        let seen = Arc::new(AtomicU32::new(0));
        let seen_cb = Arc::clone(&seen);

        bus.subscribe_passive(
            &observer,
            "*",
            Arc::new(move |_, _, _, _| {
                seen_cb.fetch_add(1, Ordering::SeqCst);
            }),
        )
        .unwrap();

        let counts: Arc<Mutex<Vec<u32>>> = Default::default();
        let counts_cb = Arc::clone(&counts);
        bus.watch_interest(
            &producer,
            "kuranne/audio.tick",
            Arc::new(move |_, count| counts_cb.lock().unwrap().push(count)),
        )
        .unwrap();

        bus.publish(&producer, "kuranne/audio.tick", b"{}", "application/json", ptr::null())
            .unwrap();
        assert_eq!(seen.load(Ordering::SeqCst), 1);
        assert!(counts.lock().unwrap().is_empty());
    }

    #[test]
    fn c_rpc_ignores_duplicate_and_late_async_replies_safely() {
        use std::thread;

        unsafe extern "C" fn double_and_late_rpc(
            _endpoint: *const c_char,
            _req: MaitilsByteSlice,
            ct: *const c_char,
            _ext: *const MaitilsExtHeader,
            reply_fn: Option<MaitilsBusReplyFn>,
            reply_ctx: *mut c_void,
            _ud: *mut c_void,
        ) {
            let reply = reply_fn.unwrap();
            reply(true, MaitilsByteSlice::from_bytes(b"first"), ct, ptr::null(), reply_ctx);
            reply(true, MaitilsByteSlice::from_bytes(b"second"), ct, ptr::null(), reply_ctx);
            let ctx_addr = reply_ctx as usize;
            let _ = thread::spawn(move || {
                let late_ct = CString::new("text/plain").unwrap();
                reply(
                    true,
                    MaitilsByteSlice::from_bytes(b"late"),
                    late_ct.as_ptr(),
                    ptr::null(),
                    ctx_addr as *mut c_void,
                );
            })
            .join();
        }

        let bus = NeutralPluginBus::new();
        let handler = wrap_c_rpc_handler(double_and_late_rpc, ptr::null_mut());
        bus.register_rpc(&BusParticipant::host(), "demo/late.ping", handler)
            .unwrap();
        let reply = bus.call_rpc("demo/late.ping", b"", "text/plain", ptr::null());
        assert_eq!(
            reply,
            BusRpcReply::Ok {
                payload: b"first".to_vec(),
                content_type: "text/plain".into(),
            }
        );
    }
}
