import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Vision

/// Scan mode controlling QR/barcode vs OCR text execution order.
enum OCRScanMode: String, Sendable {
    case smart
    case textOnly = "text_only"
    case qrOnly = "qr_only"
}

/// Parameters controlling an Apple Vision recognition pass.
struct VisionScanOptions: Sendable {
    let mode: OCRScanMode
    let accurate: Bool
    let autoDetectLanguage: Bool
    let languages: [String]
    let keepLineBreaks: Bool
    let scanBarcodes: Bool
}

/// Recognized OCR text or barcode payload returned by `VisionOCRService`.
struct VisionScanResult: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case qr(symbology: String)
        case text(lineCount: Int)
    }

    let kind: Kind
    let content: String
    let safeWebURL: URL?

    var kindDisplayLabel: String {
        switch kind {
        case .qr(let symbology):
            return symbology.isEmpty ? "QR / Barcode" : symbology
        case .text(let lineCount):
            return lineCount == 1 ? "OCR Text (1 line)" : "OCR Text (\(lineCount) lines)"
        }
    }
}

private struct SendableCGImage: @unchecked Sendable {
    let image: CGImage
}

/// Offline macOS region capture (`ScreenCaptureKit`) and Apple Vision OCR / QR decoder.
///
/// Captures selected regions completely in-process via `SCScreenshotManager` at native
/// Retina resolution with zero subprocesses and zero temporary files on disk.
enum VisionOCRService {
    /// Returns whether macOS has granted Screen Recording permission to this app.
    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Prompts macOS Screen Recording permission dialog (or adds app to the Settings list).
    @discardableResult
    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Captures the user-selected display region in-process using `ScreenCaptureKit`.
    static func captureRegionImage(selection: ScreenRegionSelection) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == selection.displayID })
                ?? content.displays.first else {
                NSLog("VisionOCRService: no matching SCDisplay for displayID %u", selection.displayID)
                return nil
            }

            // Defense-in-depth: exclude any high-layer overlay window owned by this process.
            let selfPID = ProcessInfo.processInfo.processIdentifier
            let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
            let excludedWindows = content.windows.filter {
                $0.owningApplication?.processID == selfPID && $0.windowLayer >= screenSaverLayer
            }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)

            let displayBounds = CGRect(x: 0, y: 0, width: display.width, height: display.height)
            let clamped = selection.localTopLeftRect.intersection(displayBounds)
            guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else {
                return nil
            }

            let config = SCStreamConfiguration()
            config.sourceRect = clamped
            config.width = max(1, Int((clamped.width * selection.backingScaleFactor).rounded()))
            config.height = max(1, Int((clamped.height * selection.backingScaleFactor).rounded()))
            config.showsCursor = false
            config.scalesToFit = true

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            NSLog("VisionOCRService: ScreenCaptureKit capture failed: %@", error.localizedDescription)
            return nil
        }
    }

    /// Reads an image from the general pasteboard if present.
    @MainActor
    static func clipboardCGImage() -> CGImage? {
        let pb = NSPasteboard.general
        if let png = pb.data(forType: .png), let img = loadCGImage(from: png) {
            return img
        }
        if let tiff = pb.data(forType: .tiff), let img = loadCGImage(from: tiff) {
            return img
        }
        if let nsImage = NSImage(pasteboard: pb) {
            var rect = CGRect(origin: .zero, size: nsImage.size)
            return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        return nil
    }

    /// Reads a local image file after expanding `~` and verifying readability.
    static func fileCGImage(at rawPath: String) -> CGImage? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue,
              FileManager.default.isReadableFile(atPath: url.path) else {
            return nil
        }
        return loadCGImage(from: url)
    }

    /// Runs QR/barcode detection and/or Thai+English text recognition off the main actor.
    static func recognize(cgImage: CGImage, options: VisionScanOptions) async -> VisionScanResult? {
        let wrapped = SendableCGImage(image: cgImage)
        return await Task.detached(priority: .userInitiated) {
            let handler = VNImageRequestHandler(cgImage: wrapped.image, options: [:])

            // 1. Check QR codes and barcodes first when allowed.
            if options.mode != .textOnly && options.scanBarcodes {
                let barcodeRequest = VNDetectBarcodesRequest()
                do {
                    try handler.perform([barcodeRequest])
                    let observations = barcodeRequest.results ?? []
                    var seen = Set<String>()
                    var payloads: [String] = []
                    var firstSymbology = "QR Code"
                    for obs in observations {
                        guard let raw = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !raw.isEmpty,
                              seen.insert(raw).inserted else {
                            continue
                        }
                        if payloads.isEmpty {
                            firstSymbology = friendlySymbologyName(obs.symbology)
                        }
                        payloads.append(raw)
                    }
                    if !payloads.isEmpty {
                        let joined = payloads.joined(separator: "\n")
                        let url = payloads.count == 1 ? safeWebURL(from: payloads[0]) : nil
                        return VisionScanResult(
                            kind: .qr(symbology: firstSymbology),
                            content: joined,
                            safeWebURL: url
                        )
                    }
                } catch {
                    NSLog("VisionOCRService: barcode detection failed: %@", error.localizedDescription)
                }
            }

            if options.mode == .qrOnly {
                return nil
            }

            // 2. Run offline OCR text recognition.
            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = options.accurate ? .accurate : .fast
            textRequest.usesLanguageCorrection = true
            textRequest.automaticallyDetectsLanguage = options.autoDetectLanguage
            let supportedLangs = Set((try? textRequest.supportedRecognitionLanguages()) ?? [])
            let cleanedLangs = options.languages
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && (supportedLangs.isEmpty || supportedLangs.contains($0)) }
            if !cleanedLangs.isEmpty {
                textRequest.recognitionLanguages = cleanedLangs
            }

            do {
                try handler.perform([textRequest])
                let lines = (textRequest.results ?? []).compactMap { obs in
                    obs.topCandidates(1).first?.string
                }
                let normalized = normalizeOCRLines(lines, keepLineBreaks: options.keepLineBreaks)
                guard !normalized.isEmpty else { return nil }
                let lineCount = normalized.split(separator: "\n", omittingEmptySubsequences: true).count
                return VisionScanResult(
                    kind: .text(lineCount: max(1, lineCount)),
                    content: normalized,
                    safeWebURL: safeWebURL(from: normalized)
                )
            } catch {
                NSLog("VisionOCRService: text recognition failed: %@", error.localizedDescription)
                return nil
            }
        }.value
    }

    /// Accepts only well-formed `http://` and `https://` URLs with a non-empty host.
    static func safeWebURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              !host.contains("..") else {
            return nil
        }
        return components.url
    }

    /// Flattens whitespace and truncates cleanly for HUD toasts and Automation targets.
    static func previewSnippet(_ text: String, maxChars: Int = 64) -> String {
        let flat = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard flat.count > maxChars else { return flat }
        return String(flat.prefix(maxChars)) + "…"
    }

    // MARK: - Private Helpers

    private static func loadCGImage(from url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func loadCGImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func friendlySymbologyName(_ symbology: VNBarcodeSymbology) -> String {
        switch symbology {
        case .qr: "QR Code"
        case .aztec: "Aztec Code"
        case .pdf417: "PDF417"
        case .dataMatrix: "Data Matrix"
        case .ean13, .ean8: "EAN Barcode"
        case .upce: "UPC Barcode"
        case .code128, .code39, .code93: "Barcode"
        default: "QR / Barcode"
        }
    }

    private static func isNoSpaceScript(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x0E00...0x0E7F).contains(v) // Thai
            || (0x0E80...0x0EFF).contains(v) // Lao
            || (0x1780...0x17FF).contains(v) // Khmer
            || (0x3040...0x30FF).contains(v) // Hiragana / Katakana
            || (0x4E00...0x9FFF).contains(v) // CJK Unified Ideographs
    }

    private static func normalizeOCRLines(_ lines: [String], keepLineBreaks: Bool) -> String {
        var cleaned: [String] = []
        var prevBlank = true

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if keepLineBreaks && !prevBlank {
                    cleaned.append("")
                    prevBlank = true
                }
                continue
            }
            cleaned.append(trimmed)
            prevBlank = false
        }
        while cleaned.last == "" {
            cleaned.removeLast()
        }

        if keepLineBreaks {
            return cleaned.joined(separator: "\n")
        }

        var out = ""
        for line in cleaned {
            if out.isEmpty {
                out = line
                continue
            }
            let omitSpace: Bool = {
                guard let lastScalar = out.unicodeScalars.last,
                      let firstScalar = line.unicodeScalars.first else {
                    return false
                }
                return isNoSpaceScript(lastScalar) && isNoSpaceScript(firstScalar)
            }()
            if !omitSpace {
                out.append(" ")
            }
            out.append(line)
        }
        return out
    }
}
