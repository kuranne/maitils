import AppIntents
import Foundation

private func requireActiveWorkspaceFlow() async -> WorkspaceFlowCapability? {
    await MainActor.run {
        guard let cap = WorkspaceFlowRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

/// Spotlight / Apple Shortcuts entity representing a saved Workspace TOML profile.
struct WorkspaceFlowEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Workspace"
    static let defaultQuery = WorkspaceFlowEntityQuery()

    let id: String
    let name: String
    let dockProfile: String

    var displayRepresentation: DisplayRepresentation {
        let subtitle: LocalizedStringResource? = dockProfile.isEmpty
            ? nil
            : "Dock: \(dockProfile)"
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: subtitle,
            image: .init(systemName: "rectangle.3.group")
        )
    }
}

struct WorkspaceFlowEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WorkspaceFlowEntity] {
        let all = await MainActor.run {
            WorkspaceFlowRegistry.shared.active?.shortcutWorkspaceEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func suggestedEntities() async throws -> [WorkspaceFlowEntity] {
        await MainActor.run {
            WorkspaceFlowRegistry.shared.active?.shortcutWorkspaceEntities() ?? []
        }
    }
}

/// Spotlight / Apple Shortcuts entity representing a captured Dock Profile.
struct DockProfileEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Dock Profile"
    static let defaultQuery = DockProfileEntityQuery()

    let id: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(id)",
            image: .init(systemName: "dock.rectangle")
        )
    }
}

struct DockProfileEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [DockProfileEntity] {
        let all = await MainActor.run {
            WorkspaceFlowRegistry.shared.active?.shortcutDockEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func suggestedEntities() async throws -> [DockProfileEntity] {
        await MainActor.run {
            WorkspaceFlowRegistry.shared.active?.shortcutDockEntities() ?? []
        }
    }
}

/// Switches to a Workspace profile (ideal for Focus Mode automations in Shortcuts).
struct SwitchWorkspaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Workspace"
    static let description = IntentDescription(
        "Switches to a saved Workspace Flow profile, updating the Dock, apps, environment, and hooks.",
        categoryName: "Workspace Flow",
        searchKeywords: ["workspace", "dock", "focus"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Workspace")
    var workspace: WorkspaceFlowEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Switch Workspace to \(\.$workspace)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWorkspaceFlow() else {
            return .result(dialog: "Workspace Flow is disabled in Maitils.")
        }
        let note = await MainActor.run {
            cap.activateWorkspace(id: workspace.id, toggleIfActive: false)
            return cap.lastActionNote
        }
        return .result(dialog: "\(note)")
    }
}

/// Toggles a Workspace profile on/off (Bunch-style).
struct ToggleWorkspaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Workspace"
    static let description = IntentDescription(
        "Opens a workspace if inactive, or closes it and restores the previous Dock if already active.",
        categoryName: "Workspace Flow",
        searchKeywords: ["workspace", "dock", "focus", "toggle"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Workspace")
    var workspace: WorkspaceFlowEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Toggle Workspace \(\.$workspace)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWorkspaceFlow() else {
            return .result(dialog: "Workspace Flow is disabled in Maitils.")
        }
        let note = await MainActor.run {
            cap.activateWorkspace(id: workspace.id, toggleIfActive: true)
            return cap.lastActionNote
        }
        return .result(dialog: "\(note)")
    }
}

/// Applies a saved native macOS Dock Profile.
struct SwitchDockProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Dock"
    static let description = IntentDescription(
        "Applies a saved macOS Dock Profile without launching or closing apps.",
        categoryName: "Workspace Flow",
        searchKeywords: ["workspace", "dock", "focus"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Dock Profile")
    var profile: DockProfileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Switch Dock to \(\.$profile)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWorkspaceFlow() else {
            return .result(dialog: "Workspace Flow is disabled in Maitils.")
        }
        let note = await MainActor.run {
            cap.applyDockProfile(id: profile.id)
            return cap.lastActionNote
        }
        return .result(dialog: "\(note)")
    }
}

/// Restores the automatically backed-up original macOS Dock layout.
struct RestoreOriginalDockIntent: AppIntent {
    static let title: LocalizedStringResource = "Restore Original Dock"
    static let description = IntentDescription(
        "Restores your original macOS Dock layout backed up before the first profile switch.",
        categoryName: "Workspace Flow",
        searchKeywords: ["workspace", "dock", "focus", "restore"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWorkspaceFlow() else {
            return .result(dialog: "Workspace Flow is disabled in Maitils.")
        }
        let note = await MainActor.run {
            cap.restoreOriginalDock()
            return cap.lastActionNote
        }
        return .result(dialog: "\(note)")
    }
}
