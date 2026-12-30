import AppKit
import Foundation
import ImageIO
import MaitilsBridge
import UniformTypeIdentifiers

/// Shared bounded downsampled thumbnail cache so large images never load full bitmaps into RAM.
@MainActor
enum MaitilsThumbnailLoader {
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    static func isImageFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else {
            return false
        }
        return type.conforms(to: .image)
    }

    static func loadThumbnail(
        forFileURL url: URL,
        maxPixelSize: Int = 96,
        requireImageExtension: Bool = true
    ) -> NSImage? {
        if requireImageExtension && !isImageFile(url) {
            return nil
        }
        let key = "file:\(url.path):\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = makeThumbnail(from: source, maxPixelSize: maxPixelSize) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key)
        return image
    }

    static func loadThumbnail(
        forData data: Data,
        cacheKey: String,
        maxPixelSize: Int = 96
    ) -> NSImage? {
        let key = "data:\(cacheKey):\(maxPixelSize)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = makeThumbnail(from: source, maxPixelSize: maxPixelSize) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        cache.setObject(image, forKey: key)
        return image
    }

    static func clearCache() {
        cache.removeAllObjects()
    }

    private static func makeThumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Payload kind staged inside `Drop Shelf`.
enum ShelfItemKind: Equatable, Sendable {
    case file(url: URL)
    case text(content: String)
    case image(pngData: Data, suggestedName: String)
    case url(url: URL, title: String)
}

/// Single temporary item held on `Drop Shelf` in memory for the current session.
struct ShelfItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: ShelfItemKind
    let displayName: String
    let subtitle: String
    let byteSize: Int
    let previewImagePath: String?

    init(
        id: UUID = UUID(),
        kind: ShelfItemKind,
        displayName: String,
        subtitle: String,
        byteSize: Int = 0,
        previewImagePath: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.subtitle = subtitle
        self.byteSize = byteSize
        self.previewImagePath = previewImagePath
    }

    var isFile: Bool {
        if case .file = kind { return true }
        return false
    }

    var kindLabel: String {
        switch kind {
        case .file: "file"
        case .text: "text"
        case .image: "image"
        case .url: "url"
        }
    }

    var systemImage: String {
        switch kind {
        case .file: "doc"
        case .text: "doc.text"
        case .image: "photo"
        case .url: "link"
        }
    }

    var textRepresentation: String? {
        switch kind {
        case .text(let content): content
        case .url(let url, _): url.absoluteString
        case .file(let url): url.path
        case .image: nil
        }
    }
}

/// Materializes non-file Shelf and Clipboard items into temporary real files for drag-out.
///
/// Original file references pass through directly with zero disk copy.
enum ShelfFileExporter {
    static let exportDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("maitils-shelf-export", isDirectory: true)

    static func normalizeExtension(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." })
        let filtered = trimmed.unicodeScalars.filter { scalar in
            (scalar.value >= 48 && scalar.value <= 57) // 0-9
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
        }
        let result = String(String.UnicodeScalarView(filtered).prefix(12)).lowercased()
        return result.isEmpty ? "txt" : result
    }

    static func deriveFilename(titleHint: String, ext: String, fallbackStem: String) -> String {
        let normExt = normalizeExtension(ext)
        let collapsed = titleHint
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0").union(.controlCharacters)
        let cleaned = collapsed.unicodeScalars.map { forbidden.contains($0) ? "-" : String($0) }
            .joined()
            .replacingOccurrences(of: "..", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        let stem = String(cleaned.prefix(48)).trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        let finalStem = stem.isEmpty ? fallbackStem : stem
        return "\(finalStem).\(normExt)"
    }

    static func materializeURL(for item: ShelfItem, defaultTextExtension: String) -> URL? {
        switch item.kind {
        case .file(let url):
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .text(let content):
            let name = deriveFilename(
                titleHint: content.prefix(36).description,
                ext: defaultTextExtension,
                fallbackStem: "snippet"
            )
            return writeUniqueTempFile(filename: name, data: Data(content.utf8))
        case .image(let pngData, let suggestedName):
            let name = deriveFilename(titleHint: suggestedName, ext: "png", fallbackStem: "image")
            return writeUniqueTempFile(filename: name, data: pngData)
        case .url(let url, let title):
            if let plist = buildWeblocPlist(for: url) {
                let name = deriveFilename(
                    titleHint: title.isEmpty ? (url.host ?? "link") : title,
                    ext: "webloc",
                    fallbackStem: "link"
                )
                return writeUniqueTempFile(filename: name, data: Data(plist.utf8))
            }
            let name = deriveFilename(titleHint: title, ext: defaultTextExtension, fallbackStem: "link")
            return writeUniqueTempFile(filename: name, data: Data(url.absoluteString.utf8))
        }
    }

    static func materializeClipboardEntry(
        payload: ClipboardPayloadDTO,
        resolvedImagePath: String?,
        preview: String,
        defaultTextExtension: String
    ) -> [URL] {
        switch payload {
        case .files(let paths):
            return paths
                .map { URL(fileURLWithPath: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        case .text(let content, _):
            let name = deriveFilename(
                titleHint: preview,
                ext: defaultTextExtension,
                fallbackStem: "clipboard"
            )
            if let url = writeUniqueTempFile(filename: name, data: Data(content.utf8)) {
                return [url]
            }
            return []
        case .image(_, let mime, _):
            guard let resolvedImagePath,
                  FileManager.default.fileExists(atPath: resolvedImagePath) else {
                return []
            }
            let ext = mime.contains("jpeg") ? "jpg" : "png"
            let sourceURL = URL(fileURLWithPath: resolvedImagePath)
            if sourceURL.pathExtension.lowercased() == ext {
                return [sourceURL]
            }
            guard let data = try? Data(contentsOf: sourceURL) else {
                return [sourceURL]
            }
            let name = deriveFilename(titleHint: preview, ext: ext, fallbackStem: "clipboard-image")
            if let url = writeUniqueTempFile(filename: name, data: data) {
                return [url]
            }
            return [sourceURL]
        }
    }

    static func cleanupExportDirectory() {
        try? FileManager.default.removeItem(at: exportDirectory)
    }

    private static func writeUniqueTempFile(filename: String, data: Data) -> URL? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            var candidate = exportDirectory.appendingPathComponent(filename)
            if fm.fileExists(atPath: candidate.path) {
                let stem = candidate.deletingPathExtension().lastPathComponent
                let ext = candidate.pathExtension
                let suffix = String(UUID().uuidString.prefix(6)).lowercased()
                candidate = exportDirectory.appendingPathComponent("\(stem)-\(suffix).\(ext)")
            }
            try data.write(to: candidate, options: .atomic)
            return candidate
        } catch {
            NSLog("ShelfFileExporter: failed to write %@: %@", filename, error.localizedDescription)
            return nil
        }
    }

    private static func buildWeblocPlist(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        let escaped = url.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>URL</key>
            <string>\(escaped)</string>
        </dict>
        </plist>
        """
    }
}

/// Dropover-style shake-while-dragging detector using a global drag monitor.
///
/// Triggers only when the drag pasteboard (`NSPasteboard.Name.drag`) contains real content
/// so moving windows or resizing panes never triggers false positives.
@MainActor
final class DragShakeDetector {
    enum Sensitivity: String, Sendable {
        case low
        case normal
        case high

        var windowSeconds: TimeInterval {
            switch self {
            case .low: 0.42
            case .normal: 0.52
            case .high: 0.64
            }
        }

        var minSegmentDelta: CGFloat {
            switch self {
            case .low: 22
            case .normal: 15
            case .high: 10
            }
        }

        var requiredReversals: Int {
            switch self {
            case .low: 4
            case .normal: 3
            case .high: 3
            }
        }
    }

    var sensitivity: Sensitivity = .normal
    var onShakeDetected: (() -> Void)?

    private nonisolated(unsafe) var dragMonitor: Any?
    private nonisolated(unsafe) var upMonitor: Any?
    private var lastX: CGFloat?
    private var lastDirection: Int = 0
    private var reversalTimestamps: [TimeInterval] = []
    private var lastTriggerTime: TimeInterval = 0

    deinit {
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
        }
        if let upMonitor {
            NSEvent.removeMonitor(upMonitor)
        }
    }

    func start() {
        guard dragMonitor == nil else { return }
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.processDragSample()
            }
        }
        upMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetTracking()
            }
        }
    }

    func stop() {
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
            self.dragMonitor = nil
        }
        if let upMonitor {
            NSEvent.removeMonitor(upMonitor)
            self.upMonitor = nil
        }
        resetTracking()
    }

    private func resetTracking() {
        lastX = nil
        lastDirection = 0
        reversalTimestamps.removeAll()
    }

    private func processDragSample() {
        guard (NSEvent.pressedMouseButtons & 1) != 0 else {
            resetTracking()
            return
        }
        let dragPB = NSPasteboard(name: .drag)
        guard dragPB.availableType(from: [.fileURL, .URL, .png, .tiff, .string]) != nil else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastTriggerTime < 1.2 {
            return
        }

        let x = NSEvent.mouseLocation.x
        guard let prevX = lastX else {
            lastX = x
            return
        }

        let dx = x - prevX
        let sens = sensitivity
        guard abs(dx) >= sens.minSegmentDelta else {
            return
        }
        lastX = x

        let direction = dx > 0 ? 1 : -1
        if lastDirection != 0 && direction != lastDirection {
            reversalTimestamps.append(now)
            let cutoff = now - sens.windowSeconds
            reversalTimestamps.removeAll { $0 < cutoff }
            if reversalTimestamps.count >= sens.requiredReversals {
                lastTriggerTime = now
                resetTracking()
                onShakeDetected?()
            }
        }
        lastDirection = direction
    }
}
