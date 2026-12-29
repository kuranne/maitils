import AppKit
import ApplicationServices
import Foundation

/// Lightweight value describing a single menu bar command extracted via macOS Accessibility.
struct MenuBarActionItem: Identifiable, Equatable, Sendable {
    /// Canonical path such as `"File > Export > PDF…"` used for Automation and `⌘C` copy.
    let id: String
    let title: String
    /// Parent menu breadcrumb such as `"File ▸ Export"`.
    let breadcrumb: String
    /// Formatted native shortcut badge such as `"⌘E"` or `""` when none.
    let shortcutDisplay: String
    let isEnabled: Bool
    let isChecked: Bool
}

/// Live scanned menu item paired with its Accessibility element for direct `AXPress`.
@MainActor
struct ScannedMenuItem {
    let item: MenuBarActionItem
    let element: AXUIElement

    var id: String { item.id }
}

/// Scans, matches, fuzzy-scores, and presses menu bar commands using `AXUIElement`.
///
/// Strictly bounds traversal depth, total node count, and per-element IPC timeout so even
/// complex Electron or IDE apps remain responsive and never hang the main thread.
@MainActor
enum AXMenuBarScanner {
    private static let maxDepth = 6
    private static let maxNodes = 1_500
    private static let ipcTimeoutSeconds: Float = 0.25

    /// Scans the active menu bar of `app` and returns flattened actionable items.
    static func scan(app: NSRunningApplication, includeDisabled: Bool) -> [ScannedMenuItem] {
        guard AXIsProcessTrusted() else { return [] }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, ipcTimeoutSeconds)

        guard let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute as String) else {
            return []
        }
        AXUIElementSetMessagingTimeout(menuBar, ipcTimeoutSeconds)

        guard let topItems = copyAXChildren(menuBar) else { return [] }
        var results: [ScannedMenuItem] = []
        var seenPaths = Set<String>()
        var visitedNodes = 0

        for (index, topItem) in topItems.enumerated() {
            if visitedNodes >= maxNodes { break }
            visitedNodes += 1

            let topTitle = copyAXString(topItem, attribute: kAXTitleAttribute as String)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Skip the Apple menu (``) and unnamed system extras.
            if index == 0 && (topTitle.isEmpty || topTitle == "Apple" || topTitle == "") {
                continue
            }
            if topTitle.isEmpty { continue }

            guard let submenu = firstSubmenu(of: topItem) else { continue }
            walkMenu(
                submenu,
                pathComponents: [topTitle],
                depth: 1,
                includeDisabled: includeDisabled,
                visitedNodes: &visitedNodes,
                seenPaths: &seenPaths,
                into: &results
            )
        }

        return results
    }

    /// Finds a specific menu item by canonical path (tolerating `>`, `▸`, and `…` vs `...`).
    static func findMenuItem(in app: NSRunningApplication, path rawPath: String) -> ScannedMenuItem? {
        guard AXIsProcessTrusted() else { return nil }
        let targetSegments = normalizePathSegments(rawPath)
        guard !targetSegments.isEmpty else { return nil }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, ipcTimeoutSeconds)

        guard let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute as String),
              let topItems = copyAXChildren(menuBar) else {
            return nil
        }

        guard let topMenu = topItems.first(where: { item in
            let title = copyAXString(item, attribute: kAXTitleAttribute as String)
            return normalizeSegment(title) == targetSegments[0]
        }) else {
            return nil
        }

        guard targetSegments.count > 1, let firstMenu = firstSubmenu(of: topMenu) else {
            return nil
        }

        return findSegment(
            in: firstMenu,
            segments: targetSegments,
            segmentIndex: 1,
            displayPath: [copyAXString(topMenu, attribute: kAXTitleAttribute as String).trimmingCharacters(in: .whitespacesAndNewlines)]
        )
    }

    /// Presses a scanned menu item directly via `kAXPressAction`.
    @discardableResult
    static func performPress(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, ipcTimeoutSeconds)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    /// Ranks menu items for search queries: prefix > word boundary > title subsequence > breadcrumb match.
    static func fuzzyScore(query rawQuery: String, item: MenuBarActionItem) -> Int? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return 0 }

        let title = item.title.lowercased()
        let breadcrumb = item.breadcrumb.lowercased()
        let full = "\(breadcrumb) \(title)"

        if title == query { return 1_000 }
        if title.hasPrefix(query) { return 850 - min(200, title.count - query.count) }

        if let wordRange = title.range(of: query),
           wordRange.lowerBound == title.startIndex
            || title[title.index(before: wordRange.lowerBound)].isWhitespace
            || title[title.index(before: wordRange.lowerBound)] == "-"
            || title[title.index(before: wordRange.lowerBound)] == "/" {
            return 720 - min(150, title.count - query.count)
        }

        if title.contains(query) {
            return 600 - min(150, title.count - query.count)
        }

        if let subScore = subsequenceScore(query: query, target: title) {
            return 420 + subScore
        }

        if full.contains(query) {
            return 280
        }

        if let subScore = subsequenceScore(query: query, target: full) {
            return 120 + subScore
        }

        return nil
    }

    // MARK: - Private Traversal Helpers

    private static func walkMenu(
        _ menu: AXUIElement,
        pathComponents: [String],
        depth: Int,
        includeDisabled: Bool,
        visitedNodes: inout Int,
        seenPaths: inout Set<String>,
        into results: inout [ScannedMenuItem]
    ) {
        guard depth <= maxDepth, visitedNodes < maxNodes else { return }
        AXUIElementSetMessagingTimeout(menu, ipcTimeoutSeconds)
        guard let children = copyAXChildren(menu) else { return }

        for child in children {
            if visitedNodes >= maxNodes { break }
            visitedNodes += 1

            let role = copyAXString(child, attribute: kAXRoleAttribute as String)
            if role == kAXMenuItemRole as String || role.isEmpty {
                let rawTitle = copyAXString(child, attribute: kAXTitleAttribute as String)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip separators and unnamed items.
                if rawTitle.isEmpty { continue }

                let nextPath = pathComponents + [rawTitle]
                if let submenu = firstSubmenu(of: child) {
                    walkMenu(
                        submenu,
                        pathComponents: nextPath,
                        depth: depth + 1,
                        includeDisabled: includeDisabled,
                        visitedNodes: &visitedNodes,
                        seenPaths: &seenPaths,
                        into: &results
                    )
                    continue
                }

                let isEnabled = copyAXBool(child, attribute: kAXEnabledAttribute as String) ?? true
                if !includeDisabled && !isEnabled { continue }

                let mark = copyAXString(child, attribute: kAXMenuItemMarkCharAttribute as String)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let isChecked = !mark.isEmpty

                let canonical = nextPath.joined(separator: " > ")
                if !seenPaths.insert(canonical).inserted { continue }

                let breadcrumb = pathComponents.joined(separator: " ▸ ")
                let shortcut = formatShortcut(for: child)

                let entry = MenuBarActionItem(
                    id: canonical,
                    title: rawTitle,
                    breadcrumb: breadcrumb,
                    shortcutDisplay: shortcut,
                    isEnabled: isEnabled,
                    isChecked: isChecked
                )
                results.append(ScannedMenuItem(item: entry, element: child))
            }
        }
    }

    private static func findSegment(
        in menu: AXUIElement,
        segments: [String],
        segmentIndex: Int,
        displayPath: [String]
    ) -> ScannedMenuItem? {
        AXUIElementSetMessagingTimeout(menu, ipcTimeoutSeconds)
        guard let children = copyAXChildren(menu) else { return nil }
        let wanted = segments[segmentIndex]
        let isLast = (segmentIndex == segments.count - 1)

        for child in children {
            let rawTitle = copyAXString(child, attribute: kAXTitleAttribute as String)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle.isEmpty { continue }
            guard normalizeSegment(rawTitle) == wanted else { continue }

            let nextDisplay = displayPath + [rawTitle]
            if isLast {
                let isEnabled = copyAXBool(child, attribute: kAXEnabledAttribute as String) ?? true
                let mark = copyAXString(child, attribute: kAXMenuItemMarkCharAttribute as String)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let item = MenuBarActionItem(
                    id: nextDisplay.joined(separator: " > "),
                    title: rawTitle,
                    breadcrumb: displayPath.joined(separator: " ▸ "),
                    shortcutDisplay: formatShortcut(for: child),
                    isEnabled: isEnabled,
                    isChecked: !mark.isEmpty
                )
                return ScannedMenuItem(item: item, element: child)
            } else if let submenu = firstSubmenu(of: child) {
                return findSegment(
                    in: submenu,
                    segments: segments,
                    segmentIndex: segmentIndex + 1,
                    displayPath: nextDisplay
                )
            }
        }
        return nil
    }

    private static func firstSubmenu(of item: AXUIElement) -> AXUIElement? {
        guard let children = copyAXChildren(item) else { return nil }
        for child in children {
            let role = copyAXString(child, attribute: kAXRoleAttribute as String)
            if role == kAXMenuRole as String {
                return child
            }
        }
        return nil
    }

    private static func formatShortcut(for item: AXUIElement) -> String {
        let cmdChar = copyAXString(item, attribute: kAXMenuItemCmdCharAttribute as String)
        let virtualKey = copyAXInt(item, attribute: kAXMenuItemCmdVirtualKeyAttribute as String)
        let keyLabel: String
        if !cmdChar.isEmpty {
            keyLabel = cmdChar.uppercased()
        } else if let vk = virtualKey, let mapped = virtualKeySymbol(vk) {
            keyLabel = mapped
        } else {
            return ""
        }

        // Apple kAXMenuItemCmdModifiers flags: 0=⌘, 1=⇧, 2=⌥, 4=⌃, 8=no ⌘.
        let mods = copyAXInt(item, attribute: kAXMenuItemCmdModifiersAttribute as String) ?? 0
        var prefix = ""
        if (mods & 4) != 0 { prefix.append("⌃") }
        if (mods & 2) != 0 { prefix.append("⌥") }
        if (mods & 1) != 0 { prefix.append("⇧") }
        if (mods & 8) == 0 { prefix.append("⌘") }
        return prefix + keyLabel
    }

    private static func virtualKeySymbol(_ code: Int) -> String? {
        switch code {
        case 36: return "↩"
        case 48: return "⇥"
        case 49: return "Space"
        case 51: return "⌫"
        case 53: return "Esc"
        case 115: return "↖"
        case 116: return "⇞"
        case 117: return "⌦"
        case 119: return "↘"
        case 121: return "⇟"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default: return nil
        }
    }

    private static func normalizePathSegments(_ rawPath: String) -> [String] {
        rawPath
            .replacingOccurrences(of: "▸", with: ">")
            .split(separator: ">")
            .map { normalizeSegment(String($0)) }
            .filter { !$0.isEmpty }
    }

    private static func normalizeSegment(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "...")
            .lowercased()
    }

    private static func subsequenceScore(query: String, target: String) -> Int? {
        var tIndex = target.startIndex
        var score = 0
        var lastMatchOffset = -1
        var offset = 0

        for qChar in query {
            var matched = false
            while tIndex < target.endIndex {
                let tChar = target[tIndex]
                tIndex = target.index(after: tIndex)
                if tChar == qChar {
                    if lastMatchOffset >= 0 && offset == lastMatchOffset + 1 {
                        score += 8
                    }
                    lastMatchOffset = offset
                    offset += 1
                    matched = true
                    break
                }
                offset += 1
            }
            if !matched { return nil }
        }
        return score
    }

    // MARK: - Low-Level AX Attribute Helpers

    private static func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func copyAXChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else {
            return nil
        }
        return array
    }

    private static func copyAXString(_ element: AXUIElement, attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return ""
        }
        return (value as? String) ?? ""
    }

    private static func copyAXBool(_ element: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return nil
    }

    private static func copyAXInt(_ element: AXUIElement, attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        if let num = value as? NSNumber {
            return num.intValue
        }
        return nil
    }
}
