import AppIntents
import Foundation

private func requireActiveDropShelf() async -> DropShelfCapability? {
    await MainActor.run {
        guard let cap = DropShelfRegistry.shared.active, cap.isEnabled else {
            return nil
        }
        return cap
    }
}

/// Opens the floating Drop Shelf near the cursor.
struct OpenDropShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Drop Shelf"
    static let description = IntentDescription(
        "Opens the Maitils floating Drop Shelf near the pointer.",
        categoryName: "Drop Shelf",
        searchKeywords: ["shelf", "drop", "dropover", "files"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveDropShelf() else {
            return .result(dialog: "Drop Shelf is disabled in Maitils.")
        }
        await MainActor.run { cap.openShelf() }
        return .result(dialog: "Opened Drop Shelf.")
    }
}

/// Adds a file to the Drop Shelf and reveals it.
struct AddFileToShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Add File to Drop Shelf"
    static let description = IntentDescription(
        "Stages a file on the Maitils Drop Shelf for easy drag-out.",
        categoryName: "Drop Shelf",
        searchKeywords: ["shelf", "file", "stage", "drag"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "File")
    var file: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$file) to Drop Shelf")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveDropShelf() else {
            return .result(dialog: "Drop Shelf is disabled in Maitils.")
        }
        if let fileURL = file.fileURL {
            await MainActor.run {
                cap.addFile(path: fileURL.path)
                cap.openShelf()
            }
            return .result(dialog: "Added \(file.filename) to Drop Shelf.")
        }
        await MainActor.run {
            let ext = cap.defaultTextExtension
            let name = file.filename.isEmpty ? "item.\(ext)" : file.filename
            if let temp = try? writeIntentData(file.data, filename: name) {
                cap.addFile(path: temp.path)
                cap.openShelf()
            }
        }
        return .result(dialog: "Added \(file.filename) to Drop Shelf.")
    }

    private func writeIntentData(_ data: Data, filename: String) throws -> URL {
        let dir = ShelfFileExporter.exportDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        try data.write(to: target, options: .atomic)
        return target
    }
}

/// Adds a text snippet to the Drop Shelf.
struct AddTextToShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Text to Drop Shelf"
    static let description = IntentDescription(
        "Stages a text snippet on the Maitils Drop Shelf (exports as a text file on drag-out).",
        categoryName: "Drop Shelf",
        searchKeywords: ["shelf", "text", "snippet", "txt"]
    )
    static let openAppWhenRun: Bool = false

    @Parameter(title: "Text")
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to Drop Shelf")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveDropShelf() else {
            return .result(dialog: "Drop Shelf is disabled in Maitils.")
        }
        await MainActor.run {
            cap.addText(text)
            cap.openShelf()
        }
        return .result(dialog: "Added text to Drop Shelf.")
    }
}

/// Clears all staged items from the Drop Shelf.
struct ClearDropShelfIntent: AppIntent {
    static let title: LocalizedStringResource = "Clear Drop Shelf"
    static let description = IntentDescription(
        "Removes all staged items from the Maitils Drop Shelf.",
        categoryName: "Drop Shelf",
        searchKeywords: ["shelf", "clear", "empty"]
    )
    static let openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let cap = await requireActiveDropShelf() else {
            return .result(dialog: "Drop Shelf is disabled in Maitils.")
        }
        await MainActor.run { cap.clearAll() }
        return .result(dialog: "Cleared Drop Shelf.")
    }
}
