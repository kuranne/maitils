import AppIntents
import Foundation

private func requireActiveAutomation() async -> AutomationCapability? {
    await MainActor.run {
        guard let cap = AutomationRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

/// Spotlight / Apple Shortcuts entity representing a saved `Automation` rule.
struct AutomationRuleEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Automation Rule"
    static let defaultQuery = AutomationRuleEntityQuery()

    let id: String
    let name: String
    let isManualTrigger: Bool
    let isEnabled: Bool

    var displayRepresentation: DisplayRepresentation {
        let baseSubtitle = isManualTrigger ? "Manual Trigger" : "Rule (Manual Run)"
        let subtitle = isEnabled ? baseSubtitle : "\(baseSubtitle) · Disabled"
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(subtitle)",
            image: .init(systemName: isManualTrigger ? "play.circle" : "gearshape.2")
        )
    }
}

struct AutomationRuleEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [AutomationRuleEntity] {
        let all = await MainActor.run {
            AutomationRegistry.shared.active?.shortcutAutomationEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [AutomationRuleEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await MainActor.run {
            AutomationRegistry.shared.active?.shortcutAutomationEntities() ?? []
        }
        guard !query.isEmpty else { return all }
        return all.filter { entity in
            entity.name.lowercased().contains(query)
                || entity.id.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [AutomationRuleEntity] {
        await MainActor.run {
            AutomationRegistry.shared.active?.shortcutAutomationEntities() ?? []
        }
    }
}

/// Manually runs a saved Maitils `Automation` rule from Apple Shortcuts or Spotlight.
struct RunAutomationRuleIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Automation Rule"
    static let description = IntentDescription(
        "Manually triggers a saved Maitils Automation rule.",
        categoryName: "Automation",
        searchKeywords: ["automation", "rule", "manual", "trigger"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Rule")
    var rule: AutomationRuleEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$rule)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveAutomation() else {
            return .result(dialog: "Automation is disabled in Maitils.")
        }
        let exists = await MainActor.run {
            cap.config.rules.contains(where: { $0.id == rule.id })
        }
        guard exists else {
            return .result(dialog: "Automation rule '\(rule.name)' was not found.")
        }
        await MainActor.run {
            cap.runRule(id: rule.id, ignoreCooldown: true, isExternalURL: false)
        }
        return .result(dialog: "Started automation '\(rule.name)'.")
    }
}
