import AppIntents
import Foundation

/// Opens the Maitils unified Command Palette (uses Spotlight slot 9 of 10).
struct OpenCommandPaletteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Command Palette"
    static let description = IntentDescription(
        "Opens the unified Maitils Command Palette to search plugin actions, apps, and run quick math.",
        categoryName: "Command Palette",
        searchKeywords: ["command", "palette", "launcher", "search", "maitils"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let opened = await MainActor.run { () -> Bool in
            guard let cap = CommandPaletteRegistry.shared.active, cap.isEnabled else {
                return false
            }
            cap.openPalette()
            return true
        }
        return .result(
            dialog: opened
                ? "Opened Command Palette."
                : "Command Palette is not installed or is disabled."
        )
    }
}
