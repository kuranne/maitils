import Combine
import Foundation
import MaitilsBridge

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

extension HostPluginCapability {
    func onTriggerInterestChanged(activeTriggers: Set<String>) {}
    func evaluateCondition(id: String) -> PluginJSONValueDTO? { nil }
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
}

/// Unified Host router enabling true manifest-driven Plugin-to-Plugin integration (ABI v3).
///
/// Plugins never import or reference another plugin's ID; they declare `triggers`, `conditions`,
/// `url_actions`, `workspace_overrides`, and `services` in `PluginManifest` and communicate
/// exclusively through `PluginBus.shared`.
@MainActor
final class PluginBus: ObservableObject {
    static let shared = PluginBus()

    private final class WeakCapability {
        weak var value: (any HostPluginCapability)?
        init(_ value: any HostPluginCapability) { self.value = value }
    }

    @Published private(set) var manifests: [String: PluginManifestDTO] = [:]

    private var capabilities: [String: WeakCapability] = [:]
    private var refreshHandlers: [String: @MainActor () -> Void] = [:]
    private var triggerInterestsBySubscriber: [String: Set<String>] = [:]
    private let triggerSubject = PassthroughSubject<PluginTriggerEvent, Never>()

    private init() {}

    var triggerPublisher: AnyPublisher<PluginTriggerEvent, Never> {
        triggerSubject.eraseToAnyPublisher()
    }

    var allTriggers: [TriggerContributionDTO] {
        manifests.values
            .flatMap(\.triggers)
            .sorted { $0.id < $1.id }
    }

    var allConditions: [ConditionContributionDTO] {
        manifests.values
            .flatMap(\.conditions)
            .sorted { $0.id < $1.id }
    }

    var allUrlActions: [RegisteredUrlAction] {
        manifests.values
            .sorted { $0.name < $1.name }
            .flatMap { manifest in
                manifest.urlActions.map { spec in
                    RegisteredUrlAction(pluginID: manifest.id, pluginName: manifest.name, spec: spec)
                }
            }
    }

    var allWorkspaceOverrides: [WorkspaceOverrideContributionDTO] {
        manifests.values
            .flatMap(\.workspaceOverrides)
            .sorted {
                if $0.group != $1.group { return $0.group < $1.group }
                return $0.id < $1.id
            }
    }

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

    func unregister(id: String) {
        capabilities.removeValue(forKey: id)
        refreshHandlers.removeValue(forKey: id)
        triggerInterestsBySubscriber.removeValue(forKey: id)
        manifests.removeValue(forKey: id)
        recomputeTriggerInterests()
        scheduleAllRefreshes()
    }

    func ownerPluginID(for contributionID: String) -> String? {
        guard let dotIndex = contributionID.firstIndex(of: ".") else { return nil }
        return String(contributionID[..<dotIndex])
    }

    func isInstalled(_ pluginID: String) -> Bool {
        manifests[pluginID] != nil
    }

    // MARK: - Triggers

    func emitTrigger(id: String, target: String = "", targetNames: [String] = []) {
        triggerSubject.send(PluginTriggerEvent(id: id, target: target, targetNames: targetNames))
    }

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

    func evaluateCondition(id: String) -> PluginJSONValueDTO? {
        guard let owner = ownerPluginID(for: id),
              let cap = capabilities[owner]?.value else {
            return nil
        }
        return cap.evaluateCondition(id: id)
    }

    // MARK: - Canonical URL Routing (`maitils://<author>/<plugin>/<action>[/<arg>]`)

    @discardableResult
    func dispatchURL(_ url: URL, bypassExternalGate: Bool = false) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "maitils" || scheme == "maitils-dev" else { return false }
        guard let author = url.host?.lowercased(), !author.isEmpty else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let pluginName = parts.first?.lowercased(), !pluginName.isEmpty else { return false }
        let action = parts.dropFirst().first?.lowercased() ?? ""
        guard !action.isEmpty else { return false }
        let args = Array(parts.dropFirst(2))
        var query: [String: String] = [:]
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                if let val = item.value {
                    query[item.name.lowercased()] = val
                }
            }
        }
        let pluginID = "\(author)/\(pluginName)"
        guard let cap = capabilities[pluginID]?.value else { return false }
        return cap.handleUrlAction(
            action: action,
            args: args,
            query: query,
            bypassExternalGate: bypassExternalGate
        )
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
