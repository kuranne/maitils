import AppIntents
import Foundation

private func requireActiveWindowLayout() async -> WindowLayoutCapability? {
    await MainActor.run {
        guard let cap = WindowLayoutRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

/// Spotlight / Apple Shortcuts entity representing a saved `Window Layout`.
struct WindowLayoutEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Window Layout"
    static let defaultQuery = WindowLayoutEntityQuery()

    let id: String
    let name: String
    let windowCount: Int

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(windowCount) windows",
            image: .init(systemName: "macwindow.on.rectangle")
        )
    }
}

struct WindowLayoutEntityQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [WindowLayoutEntity] {
        let all = await MainActor.run {
            WindowLayoutRegistry.shared.active?.shortcutEntities() ?? []
        }
        let wanted = Set(identifiers)
        return all.filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [WindowLayoutEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = await MainActor.run {
            WindowLayoutRegistry.shared.active?.shortcutEntities() ?? []
        }
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query)
        }
    }

    func suggestedEntities() async throws -> [WindowLayoutEntity] {
        await MainActor.run {
            WindowLayoutRegistry.shared.active?.shortcutEntities() ?? []
        }
    }
}

/// Snap presets exposed to Apple Shortcuts.
enum WindowSnapPresetAppEnum: String, AppEnum {
    case leftHalf = "left_half"
    case rightHalf = "right_half"
    case topHalf = "top_half"
    case bottomHalf = "bottom_half"
    case maximize
    case center
    case firstThird = "first_third"
    case centerThird = "center_third"
    case lastThird = "last_third"
    case leftTwoThirds = "left_two_thirds"
    case rightTwoThirds = "right_two_thirds"
    case topLeft = "top_left"
    case topRight = "top_right"
    case bottomLeft = "bottom_left"
    case bottomRight = "bottom_right"
    case nextDisplay = "next_display"
    case previousDisplay = "previous_display"

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Window Snap Preset"
    static let caseDisplayRepresentations: [WindowSnapPresetAppEnum: DisplayRepresentation] = [
        .leftHalf: "Left Half",
        .rightHalf: "Right Half",
        .topHalf: "Top Half",
        .bottomHalf: "Bottom Half",
        .maximize: "Maximize",
        .center: "Center",
        .firstThird: "First Third",
        .centerThird: "Center Third",
        .lastThird: "Last Third",
        .leftTwoThirds: "Left Two-Thirds",
        .rightTwoThirds: "Right Two-Thirds",
        .topLeft: "Top Left Quarter",
        .topRight: "Top Right Quarter",
        .bottomLeft: "Bottom Left Quarter",
        .bottomRight: "Bottom Right Quarter",
        .nextDisplay: "Next Display",
        .previousDisplay: "Previous Display",
    ]
}

/// Applies a saved multi-display window layout.
struct ApplyWindowLayoutIntent: AppIntent {
    static let title: LocalizedStringResource = "Apply Window Layout"
    static let description = IntentDescription(
        "Moves open app windows to match a saved Maitils Window Layout.",
        categoryName: "Window Layout",
        searchKeywords: ["window", "layout", "arrange", "display"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Layout")
    var layout: WindowLayoutEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Apply \(\.$layout)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWindowLayout() else {
            return .result(dialog: "Window Layout is disabled in Maitils.")
        }
        let ok = await MainActor.run { cap.applyLayout(query: layout.id, showToast: true) }
        return .result(dialog: ok ? "Applied layout '\(layout.name)'." : "Could not apply layout '\(layout.name)'.")
    }
}

/// Snaps the frontmost window to a preset position.
struct SnapFrontmostWindowIntent: AppIntent {
    static let title: LocalizedStringResource = "Snap Frontmost Window"
    static let description = IntentDescription(
        "Snaps or tiles the frontmost window to the chosen preset.",
        categoryName: "Window Layout",
        searchKeywords: ["window", "snap", "tile", "half", "maximize", "center"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Preset", default: .leftHalf)
    var preset: WindowSnapPresetAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Snap frontmost window to \(\.$preset)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWindowLayout() else {
            return .result(dialog: "Window Layout is disabled in Maitils.")
        }
        let res = await MainActor.run { cap.snapFrontmost(preset: preset.rawValue, showToast: true) }
        switch res {
        case .success(let msg): return .result(dialog: "\(msg)")
        case .failure(let err): return .result(dialog: "\(err.message)")
        }
    }
}

/// Captures open window frames into a new saved layout.
struct CaptureWindowLayoutIntent: AppIntent {
    static let title: LocalizedStringResource = "Capture Window Layout"
    static let description = IntentDescription(
        "Saves the proportional positions of all open windows as a new layout.",
        categoryName: "Window Layout",
        searchKeywords: ["window", "capture", "save", "layout"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Name")
    var name: String

    static var parameterSummary: some ParameterSummary {
        Summary("Capture window layout named \(\.$name)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWindowLayout() else {
            return .result(dialog: "Window Layout is disabled in Maitils.")
        }
        let created = await MainActor.run { cap.captureLayout(name: name) }
        guard let created else {
            return .result(dialog: "Could not capture layout. Ensure Accessibility permission is granted.")
        }
        return .result(dialog: "Captured '\(created.name)' (\(created.windows.count) windows).")
    }
}

/// Undoes the most recent window snap or layout move.
struct UndoWindowSnapIntent: AppIntent {
    static let title: LocalizedStringResource = "Undo Window Snap"
    static let description = IntentDescription(
        "Restores the previous frame of the last snapped window.",
        categoryName: "Window Layout",
        searchKeywords: ["window", "undo", "restore", "snap"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveWindowLayout() else {
            return .result(dialog: "Window Layout is disabled in Maitils.")
        }
        let res = await MainActor.run { cap.snapFrontmost(preset: "undo", showToast: true) }
        switch res {
        case .success(let msg): return .result(dialog: "\(msg)")
        case .failure(let err): return .result(dialog: "\(err.message)")
        }
    }
}
