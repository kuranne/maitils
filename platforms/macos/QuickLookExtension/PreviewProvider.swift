import Foundation
import QuickLookUI
import UniformTypeIdentifiers

private struct RenderEnvelope: Decodable {
    let ok: Bool
    let skipped: Bool
    let html: String
    let error: String
}

/// Data-based Quick Look preview provider delegating rendering to the pure-Rust static library.
@objc(PreviewProvider)
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    private static let configSubdir = "MaitilsQuickLook"
    private static let fallbackDomain = "local.kuranne.maitils.quicklook.preview"

    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let configPath = Self.mirroredConfigPath()
        let filePath = request.fileURL.path

        guard let cPtr = filePath.withCString({ fileCStr in
            if let configPath {
                return configPath.withCString { cfgCStr in
                    maitils_ql_render_file(fileCStr, cfgCStr)
                }
            }
            return maitils_ql_render_file(fileCStr, nil)
        }) else {
            throw NSError(domain: Self.fallbackDomain, code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Quick Look renderer returned null.",
            ])
        }
        defer { maitils_ql_free_string(cPtr) }

        let data = Data(bytes: cPtr, count: strlen(cPtr))
        let envelope = try JSONDecoder().decode(RenderEnvelope.self, from: data)

        if envelope.skipped {
            throw NSError(domain: Self.fallbackDomain, code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Preview category disabled or unsupported; falling back to system Quick Look.",
            ])
        }
        if !envelope.ok {
            throw NSError(domain: Self.fallbackDomain, code: 3, userInfo: [
                NSLocalizedDescriptionKey: envelope.error.isEmpty ? "Render failed." : envelope.error,
            ])
        }

        let htmlData = Data(envelope.html.utf8)
        let reply = QLPreviewReply(
            dataOfContentType: .html,
            contentSize: CGSize(width: 860, height: 680)
        ) { replyToUpdate in
            replyToUpdate.stringEncoding = .utf8
            return htmlData
        }
        reply.title = request.fileURL.lastPathComponent
        return reply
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
