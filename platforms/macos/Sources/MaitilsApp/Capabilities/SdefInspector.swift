import AppKit
import Foundation
import MaitilsBridge

/// Value type decoded from a macOS `.sdef` Scripting Dictionary.
enum SdefValueType: Equatable, Sendable {
    case text
    case integer
    case real
    case boolean
    case enumeration([String])

    static func parse(_ rawType: String, enumerations: [String: [String]]) -> SdefValueType {
        let lower = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let values = enumerations[lower], !values.isEmpty {
            return .enumeration(values)
        }
        switch lower {
        case "integer", "number", "int", "long":
            return .integer
        case "real", "double", "float":
            return .real
        case "boolean", "bool":
            return .boolean
        default:
            return .text
        }
    }
}

/// Parameter specification for an `sdef` command.
struct SdefParamSpec: Identifiable, Equatable, Sendable {
    var id: String { isDirect ? "__direct__" : name }
    let name: String
    let description: String
    let type: SdefValueType
    let optional: Bool
    let isDirect: Bool
}

/// Command discovered from an app's `sdef` scripting dictionary.
struct SdefCommandSpec: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let description: String
    let directParameter: SdefParamSpec?
    let parameters: [SdefParamSpec]
}

/// Property declared on the `application` class in an app's `sdef` scripting dictionary.
struct SdefPropertySpec: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let description: String
    let type: SdefValueType
    let writable: Bool
}

/// Filtered, safe allowlist of scriptable commands and application properties for one bundle ID.
struct SdefAppDictionary: Equatable, Sendable {
    let bundleID: String
    let appName: String
    let commands: [SdefCommandSpec]
    let properties: [SdefPropertySpec]

    var writableProperties: [SdefPropertySpec] {
        properties.filter(\.writable)
    }

    func command(named raw: String) -> SdefCommandSpec? {
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return commands.first { $0.name.lowercased() == target }
    }

    func property(named raw: String) -> SdefPropertySpec? {
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return properties.first { $0.name.lowercased() == target }
    }
}

/// Lightweight entry for an installed app declaring `OSAScriptingDefinition` in `Info.plist`.
struct ScriptableAppEntry: Identifiable, Equatable, Sendable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
}

/// Lazy, memory-cached `/usr/bin/sdef` XML inspector and allowlist-validated AppleScript executor.
///
/// Never auto-launches closed apps and strictly validates every command, parameter, property,
/// and enumeration literal against the parsed `sdef` allowlist before invoking `NSAppleScript`.
actor SdefInspector {
    static let shared = SdefInspector()

    private static let ignoredCommands: Set<String> = [
        "open", "print", "quit", "count", "delete", "duplicate",
        "exists", "make", "move", "save", "close", "get", "set", "reopen",
    ]
    private static let ignoredProperties: Set<String> = [
        "class", "properties", "frontmost", "version", "name", "id",
    ]

    private var cache: [String: SdefAppDictionary?] = [:]
    private var cachedScriptableApps: [ScriptableAppEntry]?

    /// Discovers installed apps declaring `OSAScriptingDefinition` inside `/Applications` and `/System/Applications`.
    func discoverScriptableApps() -> [ScriptableAppEntry] {
        if let cachedScriptableApps {
            return cachedScriptableApps
        }

        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
        ]
        var seen = Set<String>()
        var results: [ScriptableAppEntry] = []

        for root in roots {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for item in items where item.pathExtension == "app" {
                guard let bundle = Bundle(url: item),
                      let bundleID = bundle.bundleIdentifier,
                      !seen.contains(bundleID),
                      let sdefName = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
                      !sdefName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                seen.insert(bundleID)
                let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? item.deletingPathExtension().lastPathComponent
                results.append(ScriptableAppEntry(bundleID: bundleID, name: displayName))
            }
        }

        results.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        cachedScriptableApps = results
        return results
    }

    /// Loads and caches the parsed `SdefAppDictionary` for `bundleID`.
    func dictionary(for rawBundleID: String) async -> SdefAppDictionary? {
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return nil }
        if let cached = cache[bundleID] {
            return cached
        }

        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            cache[bundleID] = nil
            return nil
        }

        let result = await ProcessRunner.runAsync("/usr/bin/sdef", arguments: [appURL.path])
        guard result.succeeded,
              !result.stdout.isEmpty,
              let xmlData = result.stdout.data(using: .utf8) else {
            cache[bundleID] = nil
            return nil
        }

        let appName = Bundle(url: appURL)?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? appURL.deletingPathExtension().lastPathComponent
        let parser = SdefXMLParser(bundleID: bundleID, appName: appName, ignoredCommands: Self.ignoredCommands, ignoredProperties: Self.ignoredProperties)
        let parsed = parser.parse(xmlData)
        let nonEmpty = (parsed.commands.isEmpty && parsed.properties.isEmpty) ? nil : parsed
        cache[bundleID] = nonEmpty
        return nonEmpty
    }

    /// Executes an allowlisted `sdef` command on an already-running app (never auto-launches).
    func executeCommand(
        bundleID rawBundleID: String,
        commandName: String,
        directValue: String,
        params: [String: PluginJSONValueDTO]
    ) async -> Result<String?, PluginBridgeError> {
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else {
            return .failure(PluginBridgeError("No target app selected"))
        }
        guard isAppRunning(bundleID: bundleID) else {
            return .failure(PluginBridgeError("App '\(bundleID)' is not running (skipped)"))
        }
        guard let dict = await dictionary(for: bundleID) else {
            return .failure(PluginBridgeError("No scripting dictionary (sdef) found for '\(bundleID)'"))
        }
        guard let cmd = dict.command(named: commandName) else {
            return .failure(PluginBridgeError("Command '\(commandName)' is not allowed by \(dict.appName) sdef"))
        }

        guard MaitilsSecurityValidators.isSafeAppleScriptIdentifier(cmd.name) else {
            return .failure(PluginBridgeError("Blocked unsafe AppleScript command identifier '\(cmd.name)'"))
        }
        var parts: [String] = [cmd.name]
        if let directSpec = cmd.directParameter {
            let trimmedDirect = directValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDirect.isEmpty {
                guard let literal = Self.appleScriptLiteral(from: trimmedDirect, type: directSpec.type) else {
                    return .failure(PluginBridgeError("Invalid direct parameter value '\(trimmedDirect)' for \(cmd.name)"))
                }
                parts.append(literal)
            } else if !directSpec.optional {
                return .failure(PluginBridgeError("Missing required parameter for '\(cmd.name)'"))
            }
        }

        for paramSpec in cmd.parameters {
            guard let rawVal = params[paramSpec.name] else {
                if !paramSpec.optional {
                    return .failure(PluginBridgeError("Missing required parameter '\(paramSpec.name)'"))
                }
                continue
            }
            let strVal = Self.jsonValueString(rawVal)
            if strVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && paramSpec.optional {
                continue
            }
            guard MaitilsSecurityValidators.isSafeAppleScriptIdentifier(paramSpec.name) else {
                return .failure(PluginBridgeError("Blocked unsafe AppleScript parameter identifier '\(paramSpec.name)'"))
            }
            guard let literal = Self.appleScriptLiteral(from: strVal, type: paramSpec.type) else {
                return .failure(PluginBridgeError("Invalid value '\(strVal)' for parameter '\(paramSpec.name)'"))
            }
            parts.append("\(paramSpec.name) \(literal)")
        }

        let script = """
        tell application id "\(Self.escapeAppleScript(bundleID))"
            \(parts.joined(separator: " "))
        end tell
        """
        return Self.runAppleScript(script, label: "\(dict.appName) · \(cmd.name)")
    }

    /// Sets an allowlisted writable application property on an already-running app (never auto-launches).
    func setProperty(
        bundleID rawBundleID: String,
        propertyName: String,
        value: String
    ) async -> Result<String?, PluginBridgeError> {
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else {
            return .failure(PluginBridgeError("No target app selected"))
        }
        guard isAppRunning(bundleID: bundleID) else {
            return .failure(PluginBridgeError("App '\(bundleID)' is not running (skipped)"))
        }
        guard let dict = await dictionary(for: bundleID) else {
            return .failure(PluginBridgeError("No scripting dictionary (sdef) found for '\(bundleID)'"))
        }
        guard let prop = dict.property(named: propertyName), prop.writable else {
            return .failure(PluginBridgeError("Writable property '\(propertyName)' not allowed by \(dict.appName) sdef"))
        }
        guard MaitilsSecurityValidators.isSafeAppleScriptIdentifier(prop.name) else {
            return .failure(PluginBridgeError("Blocked unsafe AppleScript property identifier '\(prop.name)'"))
        }
        guard let literal = Self.appleScriptLiteral(from: value, type: prop.type) else {
            return .failure(PluginBridgeError("Invalid value '\(value)' for property '\(prop.name)'"))
        }

        let script = """
        tell application id "\(Self.escapeAppleScript(bundleID))"
            set \(prop.name) to \(literal)
        end tell
        """
        return Self.runAppleScript(script, label: "\(dict.appName) · \(prop.name) = \(value)")
    }

    /// Reads an allowlisted application property as a normalized string on an already-running app.
    func readProperty(bundleID rawBundleID: String, propertyName: String) async -> String? {
        let bundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty, isAppRunning(bundleID: bundleID) else {
            return nil
        }
        guard let dict = await dictionary(for: bundleID),
              let prop = dict.property(named: propertyName),
              MaitilsSecurityValidators.isSafeAppleScriptIdentifier(prop.name) else {
            return nil
        }

        let script = """
        tell application id "\(Self.escapeAppleScript(bundleID))"
            return (\(prop.name) as string)
        end tell
        """
        var errorDict: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else {
            return nil
        }
        let result = appleScript.executeAndReturnError(&errorDict)
        if errorDict != nil {
            return nil
        }
        return result.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isAppRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    private static func runAppleScript(_ source: String, label: String) -> Result<String?, PluginBridgeError> {
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return .failure(PluginBridgeError("Failed to compile AppleScript for \(label)"))
        }
        _ = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let message = (errorDict[NSAppleScript.errorMessage] as? String)
                ?? "AppleScript error executing \(label)"
            return .failure(PluginBridgeError(message))
        }
        return .success(label)
    }

    private static func jsonValueString(_ value: PluginJSONValueDTO) -> String {
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .null: return ""
        }
    }

    private static func appleScriptLiteral(from raw: String, type: SdefValueType) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case .integer:
            guard let n = Int(trimmed) else { return nil }
            return String(n)
        case .real:
            guard let d = Double(trimmed), d.isFinite else { return nil }
            return String(d)
        case .boolean:
            switch trimmed.lowercased() {
            case "true", "yes", "1": return "true"
            case "false", "no", "0": return "false"
            default: return nil
            }
        case .enumeration(let allowed):
            guard let exact = allowed.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }),
                  MaitilsSecurityValidators.isSafeAppleScriptIdentifier(exact) else {
                return nil
            }
            return exact
        case .text:
            return "\"\(escapeAppleScript(raw))\""
        }
    }

    private static func escapeAppleScript(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

/// Focused XML parser turning macOS `.sdef` output into `SdefAppDictionary`.
private final class SdefXMLParser: NSObject, XMLParserDelegate {
    private struct RawParam {
        let name: String
        let description: String
        let type: String
        let optional: Bool
        let isDirect: Bool
    }

    private struct RawCommand {
        let name: String
        let description: String
        var directParameter: RawParam?
        var parameters: [RawParam] = []
    }

    private struct RawProperty {
        let name: String
        let description: String
        let type: String
        let writable: Bool
    }

    private let bundleID: String
    private let appName: String
    private let ignoredCommands: Set<String>
    private let ignoredProperties: Set<String>

    private var enumerations: [String: [String]] = [:]
    private var currentEnumName: String?
    private var currentCommand: RawCommand?
    private var rawCommands: [RawCommand] = []
    private var inApplicationClass = false
    private var rawProperties: [RawProperty] = []

    init(
        bundleID: String,
        appName: String,
        ignoredCommands: Set<String>,
        ignoredProperties: Set<String>
    ) {
        self.bundleID = bundleID
        self.appName = appName
        self.ignoredCommands = ignoredCommands
        self.ignoredProperties = ignoredProperties
    }

    func parse(_ data: Data) -> SdefAppDictionary {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()

        var seenCommands = Set<String>()
        let commands: [SdefCommandSpec] = rawCommands.compactMap { raw in
            let key = raw.name.lowercased()
            guard !key.isEmpty, !ignoredCommands.contains(key), seenCommands.insert(key).inserted else {
                return nil
            }
            let direct = raw.directParameter.map {
                SdefParamSpec(
                    name: $0.name,
                    description: $0.description,
                    type: SdefValueType.parse($0.type, enumerations: enumerations),
                    optional: $0.optional,
                    isDirect: true
                )
            }
            let params = raw.parameters.map {
                SdefParamSpec(
                    name: $0.name,
                    description: $0.description,
                    type: SdefValueType.parse($0.type, enumerations: enumerations),
                    optional: $0.optional,
                    isDirect: false
                )
            }
            return SdefCommandSpec(
                name: raw.name,
                description: raw.description,
                directParameter: direct,
                parameters: params
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        var seenProps = Set<String>()
        let properties: [SdefPropertySpec] = rawProperties.compactMap { raw in
            let key = raw.name.lowercased()
            guard !key.isEmpty, !ignoredProperties.contains(key), seenProps.insert(key).inserted else {
                return nil
            }
            // Skip complex object references (e.g. "current track" of type "track") in v1.
            let lowerType = raw.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isEnum = enumerations[lowerType] != nil
            let isScalar = ["text", "string", "integer", "number", "int", "long", "real", "double", "float", "boolean", "bool"].contains(lowerType)
            guard isEnum || isScalar else {
                return nil
            }
            return SdefPropertySpec(
                name: raw.name,
                description: raw.description,
                type: SdefValueType.parse(raw.type, enumerations: enumerations),
                writable: raw.writable
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return SdefAppDictionary(
            bundleID: bundleID,
            appName: appName,
            commands: commands,
            properties: properties
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if attributeDict["hidden"]?.lowercased() == "yes" {
            return
        }

        switch elementName {
        case "enumeration":
            if let name = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !name.isEmpty {
                currentEnumName = name
            }
        case "enumerator":
            if let enumName = currentEnumName,
               let val = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               MaitilsSecurityValidators.isSafeAppleScriptIdentifier(val) {
                enumerations[enumName, default: []].append(val)
            }
        case "command":
            if let name = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               MaitilsSecurityValidators.isSafeAppleScriptIdentifier(name) {
                currentCommand = RawCommand(
                    name: name,
                    description: attributeDict["description"] ?? ""
                )
            }
        case "direct-parameter":
            guard currentCommand != nil else { return }
            let type = attributeDict["type"] ?? "text"
            let optional = attributeDict["optional"]?.lowercased() == "yes"
            currentCommand?.directParameter = RawParam(
                name: "value",
                description: attributeDict["description"] ?? "",
                type: type,
                optional: optional,
                isDirect: true
            )
        case "parameter":
            guard currentCommand != nil,
                  let name = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  MaitilsSecurityValidators.isSafeAppleScriptIdentifier(name) else {
                return
            }
            let type = attributeDict["type"] ?? "text"
            let optional = attributeDict["optional"]?.lowercased() == "yes"
            currentCommand?.parameters.append(
                RawParam(
                    name: name,
                    description: attributeDict["description"] ?? "",
                    type: type,
                    optional: optional,
                    isDirect: false
                )
            )
        case "class":
            if attributeDict["name"]?.lowercased() == "application" {
                inApplicationClass = true
            }
        case "class-extension":
            if attributeDict["extends"]?.lowercased() == "application" {
                inApplicationClass = true
            }
        case "property":
            guard inApplicationClass,
                  let name = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  MaitilsSecurityValidators.isSafeAppleScriptIdentifier(name) else {
                return
            }
            let type = attributeDict["type"] ?? "text"
            let access = (attributeDict["access"] ?? "rw").lowercased()
            let writable = access.contains("w")
            rawProperties.append(
                RawProperty(
                    name: name,
                    description: attributeDict["description"] ?? "",
                    type: type,
                    writable: writable
                )
            )
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        switch elementName {
        case "enumeration":
            currentEnumName = nil
        case "command":
            if let cmd = currentCommand {
                rawCommands.append(cmd)
                currentCommand = nil
            }
        case "class", "class-extension":
            inApplicationClass = false
        default:
            break
        }
    }
}
