import Foundation

/// Provides the active tab URL for supported macOS web browsers.
public protocol BrowserTabURLProvider: Sendable {
    /// Returns the active tab URL for the browser identified by `bundleID`, if available.
    func activeTabURL(for bundleID: String) async -> String?
}

/// Maps supported browser bundle identifiers to AppleScript queries for their active tab URL.
public enum BrowserSupport {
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

    /// Builds the AppleScript source used to inspect the front window's active tab URL.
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
}

/// Default `BrowserTabURLProvider` running `NSAppleScript` off the main thread.
public struct AppleScriptBrowserTabProvider: BrowserTabURLProvider {
    /// Creates an AppleScript-backed browser tab URL provider.
    public init() {}

    /// Executes AppleScript in a detached task so a busy browser never blocks the UI thread.
    public func activeTabURL(for bundleID: String) async -> String? {
        guard let scriptSource = BrowserSupport.appleScriptSource(for: bundleID) else {
            return nil
        }
        return await Task.detached(priority: .utility) {
            var errorInfo: NSDictionary?
            guard let script = NSAppleScript(source: scriptSource) else {
                return nil
            }
            let result = script.executeAndReturnError(&errorInfo)
            return result.stringValue
        }.value
    }
}
