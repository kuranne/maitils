import AppKit
import CoreGraphics
import Foundation
import QuickLookThumbnailing

private struct ThumbnailPayload: Decodable {
    let ok: Bool
    let skipped: Bool
    let badge: String
    let accentHex: String
    let title: String
    let subtitle: String
    let lines: [String]
    let error: String

    enum CodingKeys: String, CodingKey {
        case ok, skipped, badge, title, subtitle, lines, error
        case accentHex = "accent_hex"
    }
}

/// CoreGraphics document-card thumbnail provider backed by pure-Rust `maitils_ql_thumbnail_data`.
@objc(ThumbnailProvider)
final class ThumbnailProvider: QLThumbnailProvider {
    private static let configSubdir = "MaitilsQuickLook"
    private static let fallbackDomain = "local.kuranne.maitils.quicklook.thumbnail"

    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let configPath = Self.mirroredConfigPath()
        let filePath = request.fileURL.path

        guard let cPtr = filePath.withCString({ fileCStr in
            if let configPath {
                return configPath.withCString { cfgCStr in
                    maitils_ql_thumbnail_data(fileCStr, cfgCStr)
                }
            }
            return maitils_ql_thumbnail_data(fileCStr, nil)
        }) else {
            handler(nil, NSError(domain: Self.fallbackDomain, code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Thumbnail extractor returned null.",
            ]))
            return
        }
        defer { maitils_ql_free_string(cPtr) }

        let data = Data(bytes: cPtr, count: strlen(cPtr))
        let payload: ThumbnailPayload
        do {
            payload = try JSONDecoder().decode(ThumbnailPayload.self, from: data)
        } catch {
            handler(nil, error)
            return
        }

        if payload.skipped || !payload.ok {
            handler(nil, NSError(domain: Self.fallbackDomain, code: 2, userInfo: [
                NSLocalizedDescriptionKey: payload.error.isEmpty ? "Thumbnail skipped." : payload.error,
            ]))
            return
        }

        // Standard macOS portrait document aspect ratio (~0.77).
        let maxSize = request.maximumSize
        let height = maxSize.height
        let width = min(maxSize.width, height * 0.78)
        let contextSize = CGSize(width: max(32, floor(width)), height: max(32, floor(height)))

        let reply = QLThumbnailReply(contextSize: contextSize) { () -> Bool in
            guard let cgContext = NSGraphicsContext.current?.cgContext else {
                return false
            }
            Self.drawDocumentCard(payload: payload, in: cgContext, size: contextSize)
            return true
        }
        if !payload.badge.isEmpty {
            reply.extensionBadge = String(payload.badge.prefix(6))
        }
        handler(reply, nil)
    }

    private static func drawDocumentCard(payload: ThumbnailPayload, in ctx: CGContext, size: CGSize) {
        let rect = CGRect(origin: .zero, size: size)
        let pad = max(2, size.width * 0.04)
        let cardRect = rect.insetBy(dx: pad, dy: pad)
        let cornerRadius = max(4, cardRect.width * 0.065)

        // Subtle crisp light document page matching native macOS Finder text/PDF thumbnails.
        let path = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0.985, green: 0.985, blue: 0.992, alpha: 1.0).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(srgbRed: 0.84, green: 0.84, blue: 0.87, alpha: 1.0).cgColor)
        ctx.setLineWidth(max(1.0, cardRect.width * 0.01))
        ctx.strokePath()
        ctx.addPath(path)
        ctx.clip()

        let accent = color(fromHex: payload.accentHex)
        let headerHeight = max(14, cardRect.height * 0.145)
        let headerRect = CGRect(
            x: cardRect.minX,
            y: cardRect.maxY - headerHeight,
            width: cardRect.width,
            height: headerHeight
        )
        ctx.setFillColor(accent.withAlphaComponent(0.14).cgColor)
        ctx.fill(headerRect)

        // Thin colored bar along top edge.
        ctx.setFillColor(accent.cgColor)
        ctx.fill(CGRect(
            x: cardRect.minX,
            y: cardRect.maxY - max(2.5, cardRect.height * 0.025),
            width: cardRect.width,
            height: max(2.5, cardRect.height * 0.025)
        ))

        let innerInset = max(6, cardRect.width * 0.085)

        // Badge label inside header.
        let badgeFont = NSFont.systemFont(ofSize: max(7, headerHeight * 0.42), weight: .bold)
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: badgeFont,
            .foregroundColor: accent,
        ]
        let badgeText = payload.badge as NSString
        let badgeSize = badgeText.size(withAttributes: badgeAttrs)
        let badgeY = headerRect.midY - badgeSize.height * 0.54
        badgeText.draw(at: CGPoint(x: cardRect.minX + innerInset, y: badgeY), withAttributes: badgeAttrs)

        // Subtitle on right side of header when large enough.
        if cardRect.width >= 96 && !payload.subtitle.isEmpty {
            let subFont = NSFont.systemFont(ofSize: max(6, headerHeight * 0.3), weight: .medium)
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: subFont,
                .foregroundColor: NSColor(srgbRed: 0.42, green: 0.42, blue: 0.45, alpha: 1.0),
            ]
            let subText = payload.subtitle as NSString
            let subSize = subText.size(withAttributes: subAttrs)
            if subSize.width < cardRect.width - badgeSize.width - innerInset * 2.5 {
                subText.draw(
                    at: CGPoint(x: cardRect.maxX - innerInset - subSize.width, y: headerRect.midY - subSize.height * 0.52),
                    withAttributes: subAttrs
                )
            }
        }

        // Monospace content preview lines.
        let bodyTop = headerRect.minY - max(5, cardRect.height * 0.04)
        let bodyBottom = cardRect.minY + innerInset * 0.8
        let availableHeight = max(0, bodyTop - bodyBottom)
        let fontSize = max(5.0, min(11.0, cardRect.width * 0.048))
        let lineHeight = fontSize * 1.48
        let maxDrawableLines = Int(floor(availableHeight / lineHeight))

        if maxDrawableLines > 0 {
            let monoFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let textColor = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 0.92)
            let lineAttrs: [NSAttributedString.Key: Any] = [
                .font: monoFont,
                .foregroundColor: textColor,
            ]
            for (idx, rawLine) in payload.lines.prefix(maxDrawableLines).enumerated() {
                let y = bodyTop - CGFloat(idx + 1) * lineHeight
                (rawLine as NSString).draw(
                    at: CGPoint(x: cardRect.minX + innerInset, y: y),
                    withAttributes: lineAttrs
                )
            }
        }

        ctx.restoreGState()
    }

    private static func color(fromHex raw: String) -> NSColor {
        let cleaned = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)
        }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }

    private static func mirroredConfigPath() -> String? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = appSupport
            .appendingPathComponent(configSubdir, isDirectory: true)
            .appendingPathComponent("config.toml")
        return FileManager.default.fileExists(atPath: url.path) ? url.path : nil
    }
}
