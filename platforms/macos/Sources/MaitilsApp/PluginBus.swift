import Combine
import Foundation
import MaitilsBridge
import Observation
import SwiftUI

/// Trigger event broadcast generically across `PluginBus`.
struct PluginTriggerEvent: Sendable {
    let id: String
    let target: String
    let targetNames: [String]
    let isExternalURL: Bool

    init(id: String, target: String = "", targetNames: [String] = [], isExternalURL: Bool = false) {
        self.id = id
        self.target = target
        self.targetNames = targetNames
        self.isExternalURL = isExternalURL
    }
}

/// URL action enriched with owning plugin metadata for generic action-picker menus.
struct RegisteredUrlAction: Identifiable, Sendable {
    let pluginID: String
    let pluginName: String
    let spec: UrlActionContributionDTO

    var id: String { "\(pluginID)/\(spec.action)" }
}

/// Typed automation action enriched with owning plugin metadata for `Automation` menus.
struct RegisteredAutomationAction: Identifiable, Sendable {
    let pluginID: String
    let pluginName: String
    let spec: AutomationActionContributionDTO

    var id: String { spec.id }
}

extension HostPluginCapability {
    func onTriggerInterestChanged(activeTriggers: Set<String>) {}
    func evaluateCondition(id: String) -> PluginJSONValueDTO? { nil }
    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        evaluateCondition(id: id)
    }
    func handleUrlAction(
        action: String,
        args: [String],
        query: [String: String],
        bypassExternalGate: Bool
    ) -> Bool { false }
    /// Whether this capability permits execution triggered via an external `maitils://` URL (`MAC-04`).
    var allowsExternalUrlTriggers: Bool { false }
    func currentOverrideValue(id: String) -> String? { nil }
    func applyOverride(id: String, value: String) -> String? { nil }
    func handleServiceCall(capability: String, action: String, payload: [String: Any]) -> Any? { nil }
    func onBusTopologyChanged() {}
    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] { [] }
    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        .failure(PluginBridgeError("Unsupported automation action '\(action)'"))
    }
    func invokeAutomationAction(
        action: String,
        params: [String: PluginJSONValueDTO],
        isExternalURL: Bool
    ) -> Result<String?, PluginBridgeError> {
        invokeAutomationAction(action: action, params: params)
    }
}

/// Thin `@Observable` Swift participant bridge backed by Rust's Neutral `PluginBus` (ABI v5).
///
/// Plugins and host capabilities never import or hardcode each other's IDs:
/// - Contract discovery reads dynamically from `runtime.busDiscoverContracts(contractType:)`.
/// - Triggers publish onto Rust's `NeutralPluginBus` (`runtime.busPublish`).
/// - Capability RPC endpoints register on Rust's `NeutralPluginBus` with main-thread re-entrancy guards.
@Observable
@MainActor
final class PluginBus {
    static let shared = PluginBus()

    private final class WeakCapability: @unchecked Sendable {
        weak var value: (any HostPluginCapability)?
        init(_ value: any HostPluginCapability) { self.value = value }
    }

    private(set) var manifests: [String: PluginManifestDTO] = [:]
    private(set) var busRevision: UInt64 = 0

    @ObservationIgnored private var runtime: RustRuntime?
    @ObservationIgnored private var topologyWatchID: UInt64 = 0
    @ObservationIgnored private var registeredRpcEndpoints: [String: [String]] = [:]
    @ObservationIgnored private var capabilities: [String: WeakCapability] = [:]
    @ObservationIgnored private var refreshHandlers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var triggerInterestsBySubscriber: [String: Set<String>] = [:]
    @ObservationIgnored private let triggerSubject = PassthroughSubject<PluginTriggerEvent, Never>()

    private init() {}

    var triggerPublisher: AnyPublisher<PluginTriggerEvent, Never> {
        triggerSubject.eraseToAnyPublisher()
    }

    /// Binds this Swift bridge to the live Rust `NeutralPluginBus` owned by `runtime`.
    func bind(runtime: RustRuntime) {
        if let prev = self.runtime, topologyWatchID != 0 {
            prev.busUnwatchTopology(topologyWatchID)
            topologyWatchID = 0
        }
        self.runtime = runtime
        self.topologyWatchID = runtime.busWatchTopology { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.busRevision &+= 1
            }
        }
        busRevision &+= 1
    }

    nonisolated private static func runOnMainSync<T: Sendable>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { body() }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { body() }
        }
    }

    // MARK: - Dynamic Contract Discovery (from Rust NeutralPluginBus)

    /// All manifest- or runtime-advertised triggers sorted by contribution ID.
    var allTriggers: [TriggerContributionDTO] {
        _ = busRevision
        if let runtime {
            let discovered = runtime.busDiscoverContracts(contractType: MaitilsContractTypes.automationTriggerV1)
            if !discovered.isEmpty {
                return discovered
                    .compactMap { $0.decodeDescriptor(as: TriggerContributionDTO.self) }
                    .sorted { $0.id < $1.id }
            }
        }
        return manifests.values
            .flatMap(\.triggers)
            .sorted { $0.id < $1.id }
    }

    /// All manifest- or runtime-advertised conditions sorted by contribution ID.
    var allConditions: [ConditionContributionDTO] {
        _ = busRevision
        if let runtime {
            let discovered = runtime.busDiscoverContracts(contractType: MaitilsContractTypes.automationConditionV1)
            if !discovered.isEmpty {
                return discovered
                    .compactMap { $0.decodeDescriptor(as: ConditionContributionDTO.self) }
                    .sorted { $0.id < $1.id }
            }
        }
        return manifests.values
            .flatMap(\.conditions)
            .sorted { $0.id < $1.id }
    }

    /// All manifest- or runtime-advertised URL actions grouped cleanly by plugin name.
    var allUrlActions: [RegisteredUrlAction] {
        _ = busRevision
        if let runtime {
            let discovered = runtime.busDiscoverContracts(contractType: MaitilsContractTypes.urlActionV1)
            if !discovered.isEmpty {
                return discovered
                    .compactMap { entry -> RegisteredUrlAction? in
                        guard let spec = entry.decodeDescriptor(as: UrlActionContributionDTO.self) else { return nil }
                        let name = manifests[entry.ownerID]?.name ?? entry.ownerID
                        return RegisteredUrlAction(pluginID: entry.ownerID, pluginName: name, spec: spec)
                    }
                    .sorted {
                        if $0.pluginName != $1.pluginName { return $0.pluginName < $1.pluginName }
                        return $0.id < $1.id
                    }
            }
        }
        return manifests.values
            .sorted { $0.name < $1.name }
            .flatMap { manifest in
                manifest.urlActions.map { spec in
                    RegisteredUrlAction(pluginID: manifest.id, pluginName: manifest.name, spec: spec)
                }
            }
    }

    /// All manifest- or runtime-advertised typed automation actions grouped by plugin name.
    var allAutomationActions: [RegisteredAutomationAction] {
        _ = busRevision
        if let runtime {
            let discovered = runtime.busDiscoverContracts(contractType: MaitilsContractTypes.automationActionV1)
            if !discovered.isEmpty {
                return discovered
                    .compactMap { entry -> RegisteredAutomationAction? in
                        guard let spec = entry.decodeDescriptor(as: AutomationActionContributionDTO.self) else { return nil }
                        let name = manifests[entry.ownerID]?.name ?? entry.ownerID
                        return RegisteredAutomationAction(pluginID: entry.ownerID, pluginName: name, spec: spec)
                    }
                    .sorted {
                        if $0.pluginName != $1.pluginName { return $0.pluginName < $1.pluginName }
                        return $0.id < $1.id
                    }
            }
        }
        return manifests.values
            .sorted { $0.name < $1.name }
            .flatMap { manifest in
                manifest.automationActions.map { spec in
                    RegisteredAutomationAction(pluginID: manifest.id, pluginName: manifest.name, spec: spec)
                }
            }
    }

    /// All manifest- or runtime-advertised workspace overrides sorted by group and ID.
    var allWorkspaceOverrides: [WorkspaceOverrideContributionDTO] {
        _ = busRevision
        if let runtime {
            let discovered = runtime.busDiscoverContracts(contractType: MaitilsContractTypes.workspaceOverrideV1)
            if !discovered.isEmpty {
                return discovered
                    .compactMap { $0.decodeDescriptor(as: WorkspaceOverrideContributionDTO.self) }
                    .sorted {
                        if $0.group != $1.group { return $0.group < $1.group }
                        return $0.id < $1.id
                    }
            }
        }
        return manifests.values
            .flatMap(\.workspaceOverrides)
            .sorted {
                if $0.group != $1.group { return $0.group < $1.group }
                return $0.id < $1.id
            }
    }

    /// Registers a loaded plugin capability, its live manifest, and its Rust Bus RPC bridge endpoints.
    func register(
        id: String,
        manifest: PluginManifestDTO,
        capability: any HostPluginCapability,
        onRefresh: @escaping @MainActor () -> Void
    ) {
        capabilities[id] = WeakCapability(capability)
        refreshHandlers[id] = onRefresh
        manifests[id] = manifest
        registerHostRpcBridges(pluginID: id, capability: capability)
        busRevision &+= 1
        recomputeTriggerInterests()
        scheduleAllRefreshes()
    }

    /// Removes a plugin capability, its subscriptions, RPC bridges, and manifest from the bus.
    func unregister(id: String) {
        unregisterHostRpcBridges(pluginID: id)
        capabilities.removeValue(forKey: id)
        refreshHandlers.removeValue(forKey: id)
        triggerInterestsBySubscriber.removeValue(forKey: id)
        manifests.removeValue(forKey: id)
        busRevision &+= 1
        recomputeTriggerInterests()
        scheduleAllRefreshes()
    }

    private func registerHostRpcBridges(pluginID: String, capability: any HostPluginCapability) {
        guard let runtime else { return }
        unregisterHostRpcBridges(pluginID: pluginID)
        let weakBox = WeakCapability(capability)
        var endpoints: [String] = []

        let condEndpoint = "\(pluginID).host.condition"
        if runtime.busRegisterRpc(endpoint: condEndpoint, handler: { _, reqData, _ in
            guard let json = (try? JSONSerialization.jsonObject(with: reqData)) as? [String: Any],
                  let condID = json["id"] as? String else {
                return .failure("Invalid condition request payload")
            }
            let arg = json["value"] as? String ?? ""
            let resultData = Self.runOnMainSync { () -> Data? in
                guard let cap = weakBox.value else { return nil }
                guard let val = arg.isEmpty ? cap.evaluateCondition(id: condID) : cap.evaluateCondition(id: condID, value: arg) else {
                    return nil
                }
                return try? JSONEncoder().encode(val)
            }
            guard let resultData else { return .failure("Condition unavailable") }
            return .ok(payload: resultData, contentType: "application/json")
        }) {
            endpoints.append(condEndpoint)
        }

        let actionEndpoint = "\(pluginID).host.action"
        if runtime.busRegisterRpc(endpoint: actionEndpoint, handler: { _, reqData, _ in
            struct Req: Decodable {
                let action: String
                let params: [String: PluginJSONValueDTO]
            }
            guard let req = try? JSONDecoder().decode(Req.self, from: reqData) else {
                return .failure("Invalid automation action request payload")
            }
            let result = Self.runOnMainSync { () -> Result<String?, PluginBridgeError> in
                guard let cap = weakBox.value else {
                    return .failure(PluginBridgeError("Capability unavailable"))
                }
                return cap.invokeAutomationAction(action: req.action, params: req.params)
            }
            switch result {
            case .success(let note):
                let encoded = (try? JSONEncoder().encode(["note": note])) ?? Data("{}".utf8)
                return .ok(payload: encoded, contentType: "application/json")
            case .failure(let err):
                return .failure(err.message)
            }
        }) {
            endpoints.append(actionEndpoint)
        }

        registeredRpcEndpoints[pluginID] = endpoints
    }

    private func unregisterHostRpcBridges(pluginID: String) {
        guard let runtime, let endpoints = registeredRpcEndpoints.removeValue(forKey: pluginID) else {
            return
        }
        for ep in endpoints {
            runtime.busUnregisterRpc(endpoint: ep)
        }
    }

    /// Extracts the owning `<author>/<plugin>` ID from a dotted `<author>/<plugin>.<key>` contribution ID.
    func ownerPluginID(for contributionID: String) -> String? {
        guard let dotIndex = contributionID.firstIndex(of: ".") else { return nil }
        return String(contributionID[..<dotIndex])
    }

    /// Returns `true` when the given scoped plugin ID is currently registered.
    func isInstalled(_ pluginID: String) -> Bool {
        manifests[pluginID] != nil
    }

    // MARK: - Triggers

    /// Broadcasts a plugin trigger event onto Rust's `NeutralPluginBus` and Swift subscribers.
    func emitTrigger(
        id: String,
        target: String = "",
        targetNames: [String] = [],
        isExternalURL: Bool = false
    ) {
        if let runtime {
            let payload: [String: Any] = [
                "id": id,
                "target": target,
                "target_names": targetNames,
                "is_external_url": isExternalURL,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload) {
                runtime.busPublish(topic: id, payload: data, contentType: "application/json")
            }
        }
        triggerSubject.send(
            PluginTriggerEvent(
                id: id,
                target: target,
                targetNames: targetNames,
                isExternalURL: isExternalURL
            )
        )
    }

    /// Updates the set of external trigger/condition IDs needed by `subscriberID`.
    func setTriggerInterest(subscriberID: String, triggerIDs: Set<String>) {
        if triggerIDs.isEmpty {
            triggerInterestsBySubscriber.removeValue(forKey: subscriberID)
        } else {
            triggerInterestsBySubscriber[subscriberID] = triggerIDs
        }
        recomputeTriggerInterests()
    }

    private func recomputeTriggerInterests() {
        var combined: Set<String> = []
        for ids in triggerInterestsBySubscriber.values {
            combined.formUnion(ids)
        }
        var byOwner: [String: Set<String>] = [:]
        for triggerID in combined {
            if let owner = ownerPluginID(for: triggerID) {
                byOwner[owner, default: []].insert(triggerID)
            }
        }
        for (pluginID, box) in capabilities {
            box.value?.onTriggerInterestChanged(activeTriggers: byOwner[pluginID] ?? [])
        }
    }

    // MARK: - Conditions

    /// Lazily evaluates a manifest-declared condition predicate on its owning plugin.
    func evaluateCondition(id: String) -> PluginJSONValueDTO? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        return cap.evaluateCondition(id: id)
    }

    /// Lazily evaluates a parameterized manifest-declared condition predicate on its owning plugin.
    func evaluateCondition(id: String, value: String) -> PluginJSONValueDTO? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        return cap.evaluateCondition(id: id, value: value)
    }

    // MARK: - Canonical URL Routing (`maitils://<author>/<plugin>/<action>[/<arg>]`)

    @discardableResult
    func dispatchURL(_ url: URL, bypassExternalGate: Bool = false) -> Bool {
        guard let parsed = MaitilsPluginURL.parse(url),
              let cap = capabilities[parsed.pluginID]?.value else {
            return false
        }
        return cap.handleUrlAction(
            action: parsed.action,
            args: parsed.args,
            query: parsed.query,
            bypassExternalGate: bypassExternalGate
        )
    }

    // MARK: - Typed Automation Actions (`kuranne/automation`, ABI v5)

    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        guard let owner = ownerPluginID(for: sourceKey),
              let cap = capabilities[owner]?.value else {
            return []
        }
        return cap.dynamicOptions(for: sourceKey)
    }

    func invokeAutomationAction(
        pluginID: String,
        action: String,
        params: [String: PluginJSONValueDTO],
        isExternalURL: Bool = false
    ) -> Result<String?, PluginBridgeError> {
        guard let cap = capabilities[pluginID]?.value else {
            return .failure(PluginBridgeError("Plugin '\(pluginID)' is not installed"))
        }
        if isExternalURL && !cap.allowsExternalUrlTriggers {
            return .failure(PluginBridgeError("Plugin '\(pluginID)' blocks actions from external URL triggers"))
        }
        let result = cap.invokeAutomationAction(action: action, params: params, isExternalURL: isExternalURL)
        refreshHandlers[pluginID]?()
        return result
    }

    // MARK: - Workspace Overrides

    func currentOverrideValue(id: String) -> String? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        return cap.currentOverrideValue(id: id)
    }

    @discardableResult
    func applyOverride(id: String, value: String) -> String? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        let warning = cap.applyOverride(id: id, value: value)
        refreshHandlers[owner]?()
        return warning
    }

    // MARK: - Generic Service Bus

    func hasServiceProvider(_ capability: String) -> Bool {
        providerIDs(for: capability).isEmpty == false
    }

    @discardableResult
    func invokeService(
        capability: String,
        action: String,
        payload: [String: Any] = [:]
    ) -> Any? {
        let shouldRefresh = (action != "get_widgets" && action != "query" && action != "query_widget")
        let declared = providerIDs(for: capability)
        for pluginID in declared {
            if let result = capabilities[pluginID]?.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) {
                if shouldRefresh {
                    refreshHandlers[pluginID]?()
                }
                return result
            }
        }
        // Fallback for older installed plugin bundles whose manifest.toml predates a newly added service.
        let declaredSet = Set(declared)
        for pluginID in capabilities.keys.sorted() where !declaredSet.contains(pluginID) {
            if let result = capabilities[pluginID]?.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) {
                if shouldRefresh {
                    refreshHandlers[pluginID]?()
                }
                return result
            }
        }
        return nil
    }

    /// Targets a single plugin's service handler (used when multiple plugins provide the same capability).
    @discardableResult
    func invokeService(
        pluginID: String,
        capability: String,
        action: String,
        payload: [String: Any] = [:]
    ) -> Any? {
        let result = capabilities[pluginID]?.value?.handleServiceCall(
            capability: capability,
            action: action,
            payload: payload
        )
        if result != nil && action != "get_widgets" && action != "query" && action != "query_widget" {
            refreshHandlers[pluginID]?()
        }
        return result
    }

    /// Fans out a service call across every provider of `capability` (e.g. `palette.widget`, `palette.provider`).
    /// Does not invoke `refreshHandlers` on read-only `"get_widgets"` or `"query"` calls.
    func invokeAllServices(
        capability: String,
        action: String,
        payload: [String: Any] = [:]
    ) -> [(pluginID: String, result: Any)] {
        let shouldRefresh = (action != "get_widgets" && action != "query" && action != "query_widget")
        var results: [(pluginID: String, result: Any)] = []
        let declared = providerIDs(for: capability)
        for pluginID in declared {
            if let result = capabilities[pluginID]?.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) {
                if shouldRefresh {
                    refreshHandlers[pluginID]?()
                }
                results.append((pluginID: pluginID, result: result))
            }
        }
        let declaredSet = Set(declared)
        for pluginID in capabilities.keys.sorted() where !declaredSet.contains(pluginID) {
            if let result = capabilities[pluginID]?.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) {
                if shouldRefresh {
                    refreshHandlers[pluginID]?()
                }
                results.append((pluginID: pluginID, result: result))
            }
        }
        return results
    }

    func tryIntercept(capability: String, action: String, payload: [String: Any] = [:]) -> Bool {
        for (_, box) in capabilities {
            if let handled = box.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) as? Bool, handled {
                return true
            }
        }
        return false
    }

    private func providerIDs(for capability: String) -> [String] {
        manifests.values
            .filter { manifest in
                manifest.services.contains { $0.capability == capability && $0.role == "provider" }
            }
            .map(\.id)
            .sorted()
    }

    private func scheduleAllRefreshes() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for box in self.capabilities.values {
                box.value?.onBusTopologyChanged()
            }
            for handler in self.refreshHandlers.values {
                handler()
            }
        }
    }
}

/// Shared SwiftUI menu listing manifest-declared URL actions grouped by owning plugin name.
struct PluginActionPickerMenu: View {
    private let pluginBus = PluginBus.shared
    let onSelect: (String) -> Void

    var body: some View {
        let locale = AppLocale.effectiveLanguageCode()
        let isTH = (locale == "th")
        let groupedActions = Dictionary(grouping: pluginBus.allUrlActions, by: \.pluginName)
        if !pluginBus.allUrlActions.isEmpty {
            Menu {
                ForEach(groupedActions.keys.sorted(), id: \.self) { pluginName in
                    Section(pluginName) {
                        ForEach(groupedActions[pluginName] ?? []) { entry in
                            Button(entry.spec.localizedLabel(for: locale)) {
                                onSelect(entry.spec.example)
                            }
                        }
                    }
                }
            } label: {
                Label(
                    isTH ? "แทรกคำสั่งปลั๊กอิน…" : "Insert Plugin Action…",
                    systemImage: "plus.square.on.square"
                )
                .font(.caption)
            }
            .controlSize(.small)
            .fixedSize()
        }
    }
}
