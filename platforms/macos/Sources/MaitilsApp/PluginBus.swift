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
}

/// Unified Host router enabling true manifest-driven Plugin-to-Plugin integration (ABI v4).
///
/// Plugins never import or reference another plugin's ID; they declare `triggers`, `conditions`,
/// `url_actions`, `automation_actions`, `workspace_overrides`, and `services` in `PluginManifest`
/// and communicate exclusively through `PluginBus.shared`.
@Observable
@MainActor
final class PluginBus {
    static let shared = PluginBus()

    private final class WeakCapability {
        weak var value: (any HostPluginCapability)?
        init(_ value: any HostPluginCapability) { self.value = value }
    }

    private(set) var manifests: [String: PluginManifestDTO] = [:]

    @ObservationIgnored private var capabilities: [String: WeakCapability] = [:]
    @ObservationIgnored private var refreshHandlers: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var triggerInterestsBySubscriber: [String: Set<String>] = [:]
    @ObservationIgnored private let triggerSubject = PassthroughSubject<PluginTriggerEvent, Never>()

    private init() {}

    var triggerPublisher: AnyPublisher<PluginTriggerEvent, Never> {
        triggerSubject.eraseToAnyPublisher()
    }

    /// All manifest-declared triggers sorted by contribution ID.
    var allTriggers: [TriggerContributionDTO] {
        manifests.values
            .flatMap(\.triggers)
            .sorted { $0.id < $1.id }
    }

    /// All manifest-declared conditions sorted by contribution ID.
    var allConditions: [ConditionContributionDTO] {
        manifests.values
            .flatMap(\.conditions)
            .sorted { $0.id < $1.id }
    }

    /// All manifest-declared URL actions grouped cleanly by plugin name.
    var allUrlActions: [RegisteredUrlAction] {
        manifests.values
            .sorted { $0.name < $1.name }
            .flatMap { manifest in
                manifest.urlActions.map { spec in
                    RegisteredUrlAction(pluginID: manifest.id, pluginName: manifest.name, spec: spec)
                }
            }
    }

    /// All manifest-declared typed automation actions grouped cleanly by plugin name.
    var allAutomationActions: [RegisteredAutomationAction] {
        manifests.values
            .sorted { $0.name < $1.name }
            .flatMap { manifest in
                manifest.automationActions.map { spec in
                    RegisteredAutomationAction(pluginID: manifest.id, pluginName: manifest.name, spec: spec)
                }
            }
    }

    /// All manifest-declared workspace overrides sorted by group and ID.
    var allWorkspaceOverrides: [WorkspaceOverrideContributionDTO] {
        manifests.values
            .flatMap(\.workspaceOverrides)
            .sorted {
                if $0.group != $1.group { return $0.group < $1.group }
                return $0.id < $1.id
            }
    }

    /// Registers a loaded plugin capability and its live manifest on the bus.
    func register(
        id: String,
        manifest: PluginManifestDTO,
        capability: any HostPluginCapability,
        onRefresh: @escaping @MainActor () -> Void
    ) {
        capabilities[id] = WeakCapability(capability)
        refreshHandlers[id] = onRefresh
        manifests[id] = manifest
        recomputeTriggerInterests()
        scheduleAllRefreshes()
    }

    /// Removes a plugin capability, its subscriptions, and its manifest from the bus.
    func unregister(id: String) {
        capabilities.removeValue(forKey: id)
        refreshHandlers.removeValue(forKey: id)
        triggerInterestsBySubscriber.removeValue(forKey: id)
        manifests.removeValue(forKey: id)
        recomputeTriggerInterests()
        scheduleAllRefreshes()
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

    /// Broadcasts a plugin trigger event to all subscribers on `triggerPublisher`.
    func emitTrigger(id: String, target: String = "", targetNames: [String] = []) {
        triggerSubject.send(PluginTriggerEvent(id: id, target: target, targetNames: targetNames))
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

    /// Routes a canonical `maitils://` or `maitils-dev://` URL to its owning plugin capability.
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

    // MARK: - Typed Automation Actions (`kuranne/automation`, ABI v4)

    /// Queries dynamic picker options from the owning plugin for a `<author>/<plugin>.<source>` key.
    func dynamicOptions(for sourceKey: String) -> [LocalizedOptionDTO] {
        guard let owner = ownerPluginID(for: sourceKey),
              let cap = capabilities[owner]?.value else {
            return []
        }
        return cap.dynamicOptions(for: sourceKey)
    }

    /// Invokes a typed manifest-declared automation action on `pluginID`.
    func invokeAutomationAction(
        pluginID: String,
        action: String,
        params: [String: PluginJSONValueDTO]
    ) -> Result<String?, PluginBridgeError> {
        guard let cap = capabilities[pluginID]?.value else {
            return .failure(PluginBridgeError("Plugin '\(pluginID)' is not installed"))
        }
        let result = cap.invokeAutomationAction(action: action, params: params)
        refreshHandlers[pluginID]?()
        return result
    }

    // MARK: - Workspace Overrides

    /// Returns the live value for a `snapshot_stack` workspace override on its owning plugin.
    func currentOverrideValue(id: String) -> String? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        return cap.currentOverrideValue(id: id)
    }

    /// Applies a workspace override on its owning plugin and triggers a UI refresh.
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

    /// Returns `true` when at least one registered plugin provides `capability`.
    func hasServiceProvider(_ capability: String) -> Bool {
        providerIDs(for: capability).isEmpty == false
    }

    /// Invokes `action` on the first registered provider declaring `capability`.
    @discardableResult
    func invokeService(
        capability: String,
        action: String,
        payload: [String: Any] = [:]
    ) -> Any? {
        for pluginID in providerIDs(for: capability) {
            if let result = capabilities[pluginID]?.value?.handleServiceCall(
                capability: capability,
                action: action,
                payload: payload
            ) {
                refreshHandlers[pluginID]?()
                return result
            }
        }
        return nil
    }

    /// Broadcasts a service hook to all registered plugins until one returns `true`.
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
