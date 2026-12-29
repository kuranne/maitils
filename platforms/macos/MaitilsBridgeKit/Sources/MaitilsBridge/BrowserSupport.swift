import AppKit
import ApplicationServices
import Compression
import Foundation

/// Provides the active tab URL for supported macOS web browsers.
public protocol BrowserTabURLProvider: Sendable {
    /// Returns the active tab URL for the browser identified by `bundleID`, if available.
    func activeTabURL(for bundleID: String) async -> String?
}

/// Metadata describing a Firefox / Gecko-based browser lacking an AppleScript dictionary.
public struct GeckoBrowserSpec: Sendable {
    public let appName: String
    public let appSupportDir: String

    public init(appName: String, appSupportDir: String) {
        self.appName = appName
        self.appSupportDir = appSupportDir
    }
}

/// Maps supported browser bundle identifiers to active tab URL queries (AppleScript, AXUIElement, or mozLz4).
public enum BrowserSupport {
    private static let mozLz4Magic = Data("mozLz40\0".utf8)
    private static let maxDecodedSessionBytes = 64 * 1024 * 1024

    /// Supported Chromium-based browsers keyed by bundle identifier.
    public static let chromiumApps: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.google.Chrome.canary": "Google Chrome Canary",
        "company.thebrowser.Browser": "Arc",
        "com.brave.Browser": "Brave Browser",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.operasoftware.Opera": "Opera",
    ]

    /// Supported Safari browsers keyed by bundle identifier.
    public static let safariApps: [String: String] = [
        "com.apple.Safari": "Safari",
        "com.apple.SafariTechnologyPreview": "Safari Technology Preview",
    ]

    /// Supported Gecko-based browsers (Zen, Firefox, LibreWolf, Floorp, Waterfox) keyed by bundle identifier.
    public static let geckoApps: [String: GeckoBrowserSpec] = [
        "app.zen-browser.zen": GeckoBrowserSpec(appName: "Zen", appSupportDir: "zen"),
        "org.mozilla.firefox": GeckoBrowserSpec(appName: "Firefox", appSupportDir: "Firefox"),
        "org.mozilla.firefoxdeveloperedition": GeckoBrowserSpec(appName: "Firefox Developer Edition", appSupportDir: "Firefox"),
        "org.mozilla.nightly": GeckoBrowserSpec(appName: "Firefox Nightly", appSupportDir: "Firefox"),
        "org.mozilla.librewolf": GeckoBrowserSpec(appName: "LibreWolf", appSupportDir: "LibreWolf"),
        "one.ablaze.floorp": GeckoBrowserSpec(appName: "Floorp", appSupportDir: "Floorp"),
        "net.waterfox.waterfox": GeckoBrowserSpec(appName: "Waterfox", appSupportDir: "Waterfox"),
    ]

    /// Returns `true` when `bundleID` identifies a supported Safari, Chromium, or Gecko browser.
    public static func isSupportedBrowser(_ bundleID: String) -> Bool {
        safariApps[bundleID] != nil || chromiumApps[bundleID] != nil || geckoApps[bundleID] != nil
    }

    /// Extracts a host from a full `http(s)://` URL or a scheme-less URL-bar string (e.g. `youtube.com/watch?v=...`).
    public static func extractHost(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }

        if let parsed = URL(string: trimmed), let host = parsed.host, !host.isEmpty {
            return host
        }
        guard !trimmed.contains("://"),
              let parsed = URL(string: "https://\(trimmed)"),
              let host = parsed.host,
              !host.isEmpty,
              host.contains(".") || host.caseInsensitiveCompare("localhost") == .orderedSame else {
            return nil
        }
        return host
    }

    /// Builds the AppleScript source used to inspect the front window's active tab URL (Safari & Chromium).
    public static func appleScriptSource(for bundleID: String) -> String? {
        if let appName = safariApps[bundleID] {
            return """
            tell application "\(appName)"
                if (count of windows) > 0 then
                    return URL of current tab of front window
                end if
            end tell
            """
        }
        if let appName = chromiumApps[bundleID] {
            return """
            tell application "\(appName)"
                if (count of windows) > 0 then
                    return URL of active tab of front window
                end if
            end tell
            """
        }
        return nil
    }

    /// Decompresses a Firefox/Zen `mozLz40\0` sessionstore buffer and returns the selected tab's active URL.
    public static func decodeMozLz4SessionURL(from data: Data) -> String? {
        guard data.count > 12, data.prefix(8) == mozLz4Magic else {
            return nil
        }
        let expectedSize = Int(data.subdata(in: 8..<12).withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
        })
        guard expectedSize > 0, expectedSize <= maxDecodedSessionBytes else {
            return nil
        }

        let payload = data.subdata(in: 12..<data.count)
        var decoded = Data(count: expectedSize)
        let decodedCount = decoded.withUnsafeMutableBytes { dstPtr in
            payload.withUnsafeBytes { srcPtr in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dstBase,
                    expectedSize,
                    srcBase,
                    payload.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        guard decodedCount == expectedSize,
              let root = (try? JSONSerialization.jsonObject(with: decoded)) as? [String: Any],
              let windows = root["windows"] as? [[String: Any]],
              !windows.isEmpty else {
            return nil
        }

        let selectedWindow = (root["selectedWindow"] as? Int) ?? 1
        let windowIdx = max(0, min(windows.count - 1, selectedWindow - 1))
        let window = windows[windowIdx]
        guard let tabs = window["tabs"] as? [[String: Any]], !tabs.isEmpty else {
            return nil
        }

        let selectedTab = (window["selected"] as? Int) ?? 1
        let tabIdx = max(0, min(tabs.count - 1, selectedTab - 1))
        let tab = tabs[tabIdx]
        guard let entries = tab["entries"] as? [[String: Any]], !entries.isEmpty else {
            return nil
        }

        let entryOneBased = (tab["index"] as? Int) ?? entries.count
        let entryIdx = max(0, min(entries.count - 1, entryOneBased - 1))
        guard let url = entries[entryIdx]["url"] as? String else {
            return nil
        }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    fileprivate static func activeGeckoTabURLViaAX(bundleID: String) -> String? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return nil
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.3)
        // Best-effort nudge for Gecko to expose its accessibility tree when queried externally.
        _ = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef) != .success {
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement],
                  let first = windows.first else {
                return nil
            }
            windowRef = first
        }
        guard let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let rootWindow = unsafeDowncast(windowRef, to: AXUIElement.self)

        var queue: [(AXUIElement, Int)] = [(rootWindow, 0)]
        var visited = 0
        var urlbarCandidate: String?
        let maxDepth = 14
        let maxVisited = 500

        while !queue.isEmpty && visited < maxVisited {
            let (element, depth) = queue.removeFirst()
            visited += 1

            var roleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
            let role = (roleRef as? String) ?? ""

            if role == "AXWebArea" {
                var urlRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRef) == .success,
                   let raw = extractAXURLString(urlRef),
                   raw.hasPrefix("http://") || raw.hasPrefix("https://") {
                    return raw
                }
            }

            if urlbarCandidate == nil && (role == kAXTextFieldRole || role == kAXComboBoxRole) {
                var domIDRef: CFTypeRef?
                AXUIElementCopyAttributeValue(element, "AXDOMIdentifier" as CFString, &domIDRef)
                let domID = (domIDRef as? String) ?? ""

                var valueRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
                   let text = valueRef as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        if domID == "urlbar-input", let normalized = normalizeURLCandidate(trimmed) {
                            urlbarCandidate = normalized
                        } else if (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")),
                                  extractHost(from: trimmed) != nil {
                            urlbarCandidate = trimmed
                        }
                    }
                }
            }

            guard depth < maxDepth else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return urlbarCandidate
    }

    fileprivate static func activeGeckoTabURLViaSessionStore(appSupportDir: String) -> String? {
        let profilesDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(appSupportDir, isDirectory: true)
            .appendingPathComponent("Profiles", isDirectory: true)

        guard let profiles = try? FileManager.default.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates: [(url: URL, modified: Date)] = profiles.flatMap { profile -> [(url: URL, modified: Date)] in
            let files = [
                profile.appendingPathComponent("sessionstore-backups/recovery.jsonlz4"),
                profile.appendingPathComponent("sessionstore.jsonlz4"),
            ]
            return files.compactMap { file in
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                      let modified = attrs[.modificationDate] as? Date else {
                    return nil
                }
                return (file, modified)
            }
        }
        .sorted { $0.modified > $1.modified }

        for candidate in candidates {
            guard let data = try? Data(contentsOf: candidate.url),
                  let url = decodeMozLz4SessionURL(from: data),
                  extractHost(from: url) != nil else {
                continue
            }
            return url
        }
        return nil
    }

    private static func extractAXURLString(_ value: CFTypeRef?) -> String? {
        if let url = value as? URL {
            return url.absoluteString
        }
        if let nsURL = value as? NSURL {
            return nsURL.absoluteString
        }
        if let string = value as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func normalizeURLCandidate(_ raw: String) -> String? {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return extractHost(from: raw) != nil ? raw : nil
        }
        guard extractHost(from: raw) != nil else {
            return nil
        }
        return "https://\(raw)"
    }
}

/// Default `BrowserTabURLProvider` supporting Safari/Chromium via AppleScript and Gecko (Zen/Firefox) via AX + mozLz4.
public struct AppleScriptBrowserTabProvider: BrowserTabURLProvider {
    /// Creates a browser tab URL provider.
    public init() {}

    /// Queries the active tab URL off the main thread so a busy browser never blocks the UI thread.
    public func activeTabURL(for bundleID: String) async -> String? {
        if let scriptSource = BrowserSupport.appleScriptSource(for: bundleID) {
            return await Task.detached(priority: .utility) {
                var errorInfo: NSDictionary?
                guard let script = NSAppleScript(source: scriptSource) else {
                    return nil
                }
                let result = script.executeAndReturnError(&errorInfo)
                return result.stringValue
            }.value
        }

        if let gecko = BrowserSupport.geckoApps[bundleID] {
            return await Task.detached(priority: .utility) {
                if let axURL = BrowserSupport.activeGeckoTabURLViaAX(bundleID: bundleID) {
                    return axURL
                }
                return BrowserSupport.activeGeckoTabURLViaSessionStore(appSupportDir: gecko.appSupportDir)
            }.value
        }

        return nil
    }
}
