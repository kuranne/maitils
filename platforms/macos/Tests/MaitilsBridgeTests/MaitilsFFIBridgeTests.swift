import AppKit
import Compression
import Foundation
import SwiftUI
import XCTest
import MaitilsBridge

/// Black-box tests exercising the compiled Rust `maitils-ffi` static library and live watcher from Swift.
final class MaitilsFFIBridgeTests: XCTestCase {
    /// Verifies QueryInterface Core extensions, Neutral `PluginBus` pub/sub (JSON + binary), RPC, and contracts.
    func testFFIRoundTripAndImmediateReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-ffi-swift-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("general.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("modules/superkey.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("modules/clipboard.toml").path))

        let initialState = try XCTUnwrap(runtime.getState())
        XCTAssertEqual(initialState.pluginAPIVersion, MaitilsPluginABI.currentVersion)
        XCTAssertEqual(initialState.clipboardConfig.popupHotkey.display, "⌥V")
        XCTAssertEqual(initialState.clipboardConfig.fifoPasteHotkey.display, "⌥⇧V")

        // Verify all 7 QueryInterface Core v1 extensions resolve and unknown IDs return nil.
        for cap in [
            "maitils.core.bus/1",
            "maitils.core.plugins/1",
            "maitils.core.config/1",
            "maitils.core.superkey/1",
            "maitils.core.clipboard/1",
            "maitils.core.automation/1",
            "maitils.core.workspace/1",
        ] {
            XCTAssertTrue(runtime.hasExtension(capabilityID: cap), "Expected extension \(cap)")
        }
        XCTAssertFalse(runtime.hasExtension(capabilityID: "maitils.core.unknown/99"))

        // Verify Neutral PluginBus pub/sub with both JSON and raw binary payloads.
        final class CaptureBox: @unchecked Sendable {
            let lock = NSLock()
            var events: [(String, Data, String)] = []
        }
        let capture = CaptureBox()
        let subID = runtime.busSubscribe(topicPattern: "kuranne/ocr.*") { topic, data, ct in
            capture.lock.lock()
            capture.events.append((topic, data, ct))
            capture.lock.unlock()
        }
        XCTAssertNotEqual(subID, 0)
        XCTAssertEqual(runtime.busSubscriberCount(topic: "kuranne/ocr.captured"), 1)
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
        XCTAssertTrue(runtime.busPublish(topic: "kuranne/ocr.captured", payload: pngBytes, contentType: "image/png"))
        runtime.busUnsubscribe(subID)
        XCTAssertEqual(runtime.busSubscriberCount(topic: "kuranne/ocr.captured"), 0)

        capture.lock.lock()
        XCTAssertEqual(capture.events.count, 1)
        XCTAssertEqual(capture.events.first?.0, "kuranne/ocr.captured")
        XCTAssertEqual(capture.events.first?.1, pngBytes)
        XCTAssertEqual(capture.events.first?.2, "image/png")
        capture.lock.unlock()

        // Verify Neutral PluginBus RPC round-trip.
        XCTAssertTrue(runtime.busRegisterRpc(endpoint: "demo/echo.ping") { _, req, ct in
            .ok(payload: req, contentType: ct)
        })
        let rpcReply = runtime.busCallRpc(endpoint: "demo/echo.ping", request: Data("{\"ok\":true}".utf8))
        XCTAssertEqual(rpcReply, .ok(payload: Data("{\"ok\":true}".utf8), contentType: "application/json"))
        runtime.busUnregisterRpc(endpoint: "demo/echo.ping")

        // Verify Contract Registry advertise / discover / withdraw.
        let desc = Data("{\"label\":\"Demo Action\"}".utf8)
        XCTAssertTrue(runtime.busAdvertiseContract(
            contractType: "kuranne/automation.action/1",
            entryID: "demo/plugin.act",
            descriptorJSON: desc
        ))
        let found = runtime.busDiscoverContracts(contractType: "kuranne/automation.action/1")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.entryID, "demo/plugin.act")
        runtime.busWithdrawContract(contractType: "kuranne/automation.action/1", entryID: "demo/plugin.act")
        XCTAssertTrue(runtime.busDiscoverContracts(contractType: "kuranne/automation.action/1").isEmpty)

        // Verify Open Capability-ID UI/Effect envelopes tolerate unknown kinds gracefully.
        let unknownRowJSON = Data(#"{"kind":"vendor/ext.sparkline/1","payload":{"points":[1,2,3]}}"#.utf8)
        let row = try JSONDecoder().decode(PluginUiRowDTO.self, from: unknownRowJSON)
        if case .unknown(let kind, _) = row {
            XCTAssertEqual(kind, "vendor/ext.sparkline/1")
        } else {
            XCTFail("Expected .unknown row, got \(row)")
        }

        let unknownFxJSON = Data(#"{"kind":"vendor/ext.haptic/1","payload":{"strength":0.8}}"#.utf8)
        let fx = try JSONDecoder().decode(PluginHostEffectDTO.self, from: unknownFxJSON)
        if case .unknown(let kind, _) = fx {
            XCTAssertEqual(kind, "vendor/ext.haptic/1")
        } else {
            XCTFail("Expected .unknown effect, got \(fx)")
        }

        XCTAssertEqual(runtime.searchModules(query: "music").count, 1)
        XCTAssertEqual(runtime.searchModules(query: "hyper").count, 1)
        XCTAssertEqual(runtime.searchModules(query: "fifo").count, 1)
    }

    /// Verifies zero-allocation Super Key hot path and live TOML reload across the C ABI.
    func testSuperKeyFFIHotPathAndPerModuleConfig() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-superkey-ffi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 1000), .suppress)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 1120), .emitTapKey(53))

        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 2000), .suppress)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.otherKeyDown, timestampMs: 2040), .injectModifiers(0b0111))
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 2150), .suppress)

        let superKeyURL = tempDir.appendingPathComponent("modules/superkey.toml")
        let disk = try String(contentsOf: superKeyURL, encoding: .utf8)
        let edited = disk
            .replacingOccurrences(of: "include_shift = false", with: "include_shift = true")
            .replacingOccurrences(of: "tap_action = \"escape\"", with: "tap_action = \"none\"")
        try edited.write(to: superKeyURL, atomically: true, encoding: .utf8)

        let reloaded = try XCTUnwrap(runtime.reloadConfig())
        XCTAssertTrue(reloaded.changed)
        XCTAssertFalse(reloaded.superKeyReconfigureNeeded)
        XCTAssertEqual(reloaded.state.superKeyConfig.includeShift, true)
        XCTAssertEqual(reloaded.state.superKeyConfig.tapAction, "none")

        _ = runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 3000)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.otherKeyDown, timestampMs: 3020), .injectModifiers(0b1111))
        _ = runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 3060)
    }

    /// Verifies Always-on FIFO sequential paste, zero-copy file refs, and image size cap across C ABI.
    func testClipboardFIFOAndFileReferencesAndImageCap() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-clipboard-ffi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        // Record A, B, C -> Always-on FIFO returns A, B, then after copying D returns C, D, Empty.
        _ = runtime.recordClipboardText(text: "A", sourceApp: nil, nowMs: 1)
        _ = runtime.recordClipboardText(text: "B", sourceApp: nil, nowMs: 2)
        _ = runtime.recordClipboardText(text: "C", sourceApp: nil, nowMs: 3)

        let list = runtime.searchClipboard(query: "")
        XCTAssertEqual(list.count, 3)
        XCTAssertEqual(list[0].preview, "C")
        XCTAssertEqual(list[0].fifoPosition, 3)
        XCTAssertEqual(list[2].preview, "A")
        XCTAssertEqual(list[2].fifoPosition, 1)

        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "A")
        } else { XCTFail("Expected A") }
        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "B")
        } else { XCTFail("Expected B") }

        _ = runtime.recordClipboardText(text: "D", sourceApp: nil, nowMs: 4)
        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "C")
        } else { XCTFail("Expected C") }
        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "D")
        } else { XCTFail("Expected D") }
        if case .empty = runtime.fifoPasteNext() {
            // Expected
        } else { XCTFail("Expected empty FIFO queue") }

        // File references store paths only (byteLen == 0).
        let fileRec = try XCTUnwrap(
            runtime.recordClipboardFiles(paths: ["/tmp/archive.zip"], sourceApp: "com.apple.finder", nowMs: 5)
        )
        XCTAssertTrue(fileRec.recorded)
        let filesFound = runtime.searchClipboard(query: "archive")
        XCTAssertEqual(filesFound.first?.kindLabel, "files")
        XCTAssertEqual(filesFound.first?.byteLen, 0)

        // Cap images to 10 bytes and confirm oversized image is skipped.
        var cfg = try XCTUnwrap(runtime.getState()).clipboardConfig
        cfg.maxImageBytes = 10
        _ = runtime.saveClipboardConfig(cfg)

        let oversized = try XCTUnwrap(
            runtime.recordClipboardImage(data: Data(repeating: 9, count: 24), mime: "image/png", ext: "png", sourceApp: nil, nowMs: 6)
        )
        XCTAssertFalse(oversized.recorded)
        XCTAssertTrue(oversized.status.lastEventNote.contains("Skipped large image"))

        // Pinning & clear history (keep pinned).
        let fileID = try XCTUnwrap(filesFound.first?.id)
        _ = runtime.toggleClipboardPin(id: fileID)
        let cleared = try XCTUnwrap(runtime.clearClipboardHistory(keepPinned: true))
        XCTAssertEqual(cleared.itemCount, 1)
        XCTAssertEqual(cleared.pinnedCount, 1)

        // Clear FIFO queue.
        let fifoCleared = try XCTUnwrap(runtime.clearClipboardFIFO())
        XCTAssertEqual(fifoCleared.fifoCount, 0)

        // Verify LIFO toggle, moveClipboardEntry, and setClipboardCustomOrder across the C ABI.
        _ = runtime.clearClipboardHistory(keepPinned: false)
        _ = runtime.recordClipboardText(text: "one", sourceApp: nil, nowMs: 10)
        _ = runtime.recordClipboardText(text: "two", sourceApp: nil, nowMs: 11)
        _ = runtime.recordClipboardText(text: "three", sourceApp: nil, nowMs: 12)

        var lifoCfg = try XCTUnwrap(runtime.getState()).clipboardConfig
        lifoCfg.sequentialMode = "lifo"
        let lifoSaved = try XCTUnwrap(runtime.saveClipboardConfig(lifoCfg))
        XCTAssertEqual(lifoSaved.state.clipboardStatus.sequentialMode, "lifo")
        XCTAssertEqual(runtime.searchClipboard(query: "").first?.fifoPosition, 1)

        let items = runtime.searchClipboard(query: "")
        let idOne = items[2].id
        let idTwo = items[1].id
        let idThree = items[0].id

        let moved = try XCTUnwrap(runtime.moveClipboardEntry(sourceID: idThree, targetID: idOne))
        XCTAssertTrue(moved.changed)
        XCTAssertEqual(runtime.searchClipboard(query: "").map(\.preview), ["two", "one", "three"])

        let custom = try XCTUnwrap(runtime.setClipboardCustomOrder(ids: [idOne, idThree]))
        XCTAssertTrue(custom.changed)
        XCTAssertEqual(runtime.searchClipboard(query: "").map(\.preview), ["one", "three", "two"])

        // Verify in-place text update preserves queue order and updates stored content.
        let updatedEntry = try XCTUnwrap(runtime.updateClipboardEntryText(id: idOne, text: "ONE"))
        XCTAssertTrue(updatedEntry.changed)
        XCTAssertEqual(runtime.searchClipboard(query: "").map(\.preview), ["ONE", "three", "two"])
        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "ONE")
        } else { XCTFail("Expected ONE") }
        _ = idTwo
    }

    /// Verifies `ConfigFileWatcher` detects external TOML edits to generic plugin configs automatically.
    @MainActor
    func testLiveConfigWatcherAppliesExternalEditsAutomatically() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-watcher-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }
        let state = try XCTUnwrap(runtime.getState())
        let configURL = URL(fileURLWithPath: state.superKeyConfigPath)

        final class FlagBox: @unchecked Sendable {
            var fired = false
        }
        let flag = FlagBox()
        let watcher = ConfigFileWatcher(configDir: state.configDir, filePaths: [state.superKeyConfigPath]) {
            flag.fired = true
        }
        watcher.start()
        defer { watcher.stop() }

        let original = try String(contentsOf: configURL, encoding: .utf8)
        let modified = original.replacingOccurrences(of: "tap_timeout_ms = 250", with: "tap_timeout_ms = 320")
        try modified.write(to: configURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && !flag.fired {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(flag.fired)
        let reloaded = try XCTUnwrap(runtime.reloadConfig())
        XCTAssertEqual(reloaded.state.superKeyConfig.tapTimeoutMs, 320)
    }

    /// Verifies per-OS catalog target resolution and legacy fallback behavior.
    func testCatalogEntryTargetResolutionAndPlatformFiltering() throws {
        let currentTarget = PluginCatalogEntryDTO.currentPlatformTarget
        let targetedJSON = """
        {
          "id": "demo",
          "name": "Demo",
          "category": "Utilities",
          "version": "0.2.0",
          "plugin_api_version": 2,
          "summary": "Targeted plugin",
          "system_image": "star",
          "tint": "blue",
          "download_url": "legacy.tar.gz",
          "sha256": "legacy",
          "platforms": ["macos", "linux"],
          "targets": {
            "\(currentTarget)": { "download_url": "target.tar.gz", "sha256": "targetsha" }
          }
        }
        """
        let targeted = try JSONDecoder().decode(PluginCatalogEntryDTO.self, from: Data(targetedJSON.utf8))
        XCTAssertTrue(targeted.isSupportedOnCurrentPlatform)
        XCTAssertEqual(targeted.resolvedArtifact()?.downloadURL, "target.tar.gz")
        XCTAssertEqual(targeted.resolvedArtifact()?.sha256, "targetsha")

        let legacyJSON = """
        {
          "id": "legacy",
          "name": "Legacy",
          "category": "Utilities",
          "version": "0.2.0",
          "plugin_api_version": 2,
          "summary": "Legacy plugin",
          "system_image": "star",
          "tint": "blue",
          "download_url": "legacy.tar.gz",
          "sha256": "abc123"
        }
        """
        let legacy = try JSONDecoder().decode(PluginCatalogEntryDTO.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.isSupportedOnCurrentPlatform)
        XCTAssertEqual(legacy.resolvedArtifact()?.downloadURL, "legacy.tar.gz")

        let windowsOnlyJSON = """
        {
          "id": "win-only",
          "name": "Win Only",
          "category": "Utilities",
          "version": "0.2.0",
          "plugin_api_version": 2,
          "summary": "Windows plugin",
          "system_image": "star",
          "tint": "blue",
          "platforms": ["windows"],
          "targets": {
            "windows-x86_64": { "download_url": "win.tar.gz", "sha256": "winsha" }
          }
        }
        """
        let winOnly = try JSONDecoder().decode(PluginCatalogEntryDTO.self, from: Data(windowsOnlyJSON.utf8))
        XCTAssertFalse(winOnly.isSupportedOnCurrentPlatform)
        XCTAssertNil(winOnly.resolvedArtifact())
    }

    /// Verifies manifest native_ui decoding and crash-guard quarantine round-trip across the C ABI.
    func testManifestNativeUIAndCrashGuardQuarantineFFI() throws {
        let manifestJSON = """
        {
          "id": "demo/hybrid",
          "name": "Hybrid",
          "category": "Utilities",
          "version": "0.2.0",
          "plugin_api_version": 3,
          "summary": "Hybrid plugin",
          "system_image": "sparkles",
          "tint": "purple",
          "library": "libhybrid.dylib",
          "platforms": ["macos"],
          "native_ui": { "macos": "libhybrid_ui.dylib" }
        }
        """
        let manifest = try JSONDecoder().decode(PluginManifestDTO.self, from: Data(manifestJSON.utf8))
        XCTAssertTrue(manifest.supportsCurrentOS)
        XCTAssertEqual(manifest.nativeUILibraryForCurrentOS, "libhybrid_ui.dylib")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-crash-guard-ffi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            guard let runtime1 = RustRuntime(configDir: tempDir.path) else {
                return XCTFail("Failed to create runtime1")
            }
            XCTAssertTrue(runtime1.listQuarantinedPlugins().isEmpty)
            XCTAssertTrue(runtime1.beginPluginCrashGuard(id: "hybrid", phase: "native_ui"))
            // Simulate crash by dropping runtime1 without calling endPluginCrashGuard.
        }

        guard let runtime2 = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to create runtime2")
        }
        let quarantined = runtime2.listQuarantinedPlugins()
        XCTAssertEqual(quarantined.count, 1)
        XCTAssertEqual(quarantined.first?.pluginID, "hybrid")
        XCTAssertEqual(quarantined.first?.phase, "native_ui")

        let loadBlocked = runtime2.loadNativePlugin(id: "hybrid")
        XCTAssertEqual(loadBlocked?.ok, false)
        XCTAssertTrue(loadBlocked?.error?.contains("Disabled after previous crash") == true)

        XCTAssertTrue(runtime2.clearPluginQuarantine(id: "hybrid"))
        XCTAssertTrue(runtime2.listQuarantinedPlugins().isEmpty)
    }

    /// Verifies stateless workspace ID sanitization and TOML round-trip through `maitils-core` FFI.
    func testWorkspaceTOMLRoundTripAndSanitizeID() throws {
        XCTAssertEqual(RustRuntime.sanitizeWorkspaceID("Coding Mode!"), "coding-mode")
        XCTAssertEqual(RustRuntime.sanitizeWorkspaceID("../../etc/passwd"), "etcpasswd")
        XCTAssertNil(RustRuntime.sanitizeWorkspaceID("  ___ "))

        let profile = WorkspaceProfileDTO(
            id: "coding",
            name: "Coding",
            dockProfile: "dev",
            toggleMode: true,
            openApps: ["com.microsoft.VSCode"],
            quitApps: ["com.spotify.client"],
            openURLs: ["https://github.com"],
            openPaths: ["~/Projects"],
            environment: WorkspaceEnvironmentDTO(
                darkMode: "dark",
                hideDesktopIcons: "invalid",
                dockAutohide: "on",
                menubarAutohide: "desktop_only"
            ),
            pluginOverrides: [
                "kuranne/keep-awake.mode": "on_closed_lid",
                "kuranne/agent-noti.focus": "mute",
            ],
            onEnterShell: ["echo hi"]
        )

        let toml = try RustRuntime.serializeWorkspaceTOML(profile).get()
        XCTAssertTrue(toml.contains("dock_profile = \"dev\""))
        XCTAssertTrue(toml.contains("hide_desktop_icons = \"keep\""))
        XCTAssertTrue(toml.contains("menubar_autohide = \"desktop_only\""))
        XCTAssertTrue(toml.contains("kuranne/keep-awake.mode"))
        XCTAssertTrue(toml.contains("kuranne/agent-noti.focus"))

        let decoded = try RustRuntime.parseWorkspaceTOML(toml, fallbackID: "fallback").get()
        XCTAssertEqual(decoded.id, "coding")
        XCTAssertEqual(decoded.dockProfile, "dev")
        XCTAssertEqual(decoded.environment.darkMode, "dark")
        XCTAssertEqual(decoded.environment.hideDesktopIcons, "keep")
        XCTAssertEqual(decoded.environment.dockAutohide, "on")
        XCTAssertEqual(decoded.environment.menubarAutohide, "desktop_only")
        XCTAssertEqual(decoded.pluginOverrides["kuranne/keep-awake.mode"], "on_closed_lid")
        XCTAssertEqual(decoded.pluginOverrides["kuranne/agent-noti.focus"], "mute")
        XCTAssertEqual(decoded.openApps, ["com.microsoft.VSCode"])
        XCTAssertEqual(decoded.onEnterShell, ["echo hi"])

        if case .success = RustRuntime.parseWorkspaceTOML("toggle_mode = [broken", fallbackID: "bad") {
            XCTFail("Expected TOML parse error")
        }
    }

    /// Verifies `Automation` WHEN/IF/THEN-ELSE sequential evaluation and non-destructive legacy migration across the C ABI.
    func testAutomationEvaluateAndLegacyMigration() throws {
        let rule = AutomationRuleDTO(
            id: "music-focus",
            name: "Music Focus",
            enabled: true,
            trigger: "system.media.play",
            matchMode: "all",
            conditions: [AutomationConditionDTO(kind: "system.app.running", value: "com.microsoft.VSCode", negate: false)],
            stopOnError: true,
            thenActions: [
                AutomationStepDTO(kind: "notify", title: "Coding", position: "notch"),
                AutomationStepDTO(kind: "wait", seconds: 0.5),
                AutomationStepDTO(kind: "open_url", url: "https://example.com/1"),
                AutomationStepDTO(
                    kind: "plugin_action",
                    pluginID: "kuranne/keep-awake",
                    action: "set_mode",
                    params: ["mode": .string("1h")]
                ),
            ],
            elseActions: [
                AutomationStepDTO(kind: "shell", command: "echo fallback"),
            ]
        )
        let cfg = AutomationConfigDTO(enabled: true, rules: [rule])
        let ev = AutomationEventDTO(trigger: "system.media.play", target: "com.spotify.client")

        let thenPlans = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(runningApps: ["com.microsoft.VSCode"], mediaPlaying: true)
        )
        XCTAssertEqual(thenPlans.count, 1)
        XCTAssertEqual(thenPlans[0].branch, "then")
        XCTAssertTrue(thenPlans[0].stopOnError)
        XCTAssertEqual(thenPlans[0].steps.map(\.kind), ["notify", "wait", "open_url", "plugin_action"])
        XCTAssertEqual(thenPlans[0].steps[3].params["mode"], .string("1h"))

        let elsePlans = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(runningApps: [], mediaPlaying: true)
        )
        XCTAssertEqual(elsePlans.count, 1)
        XCTAssertEqual(elsePlans[0].branch, "else")
        XCTAssertEqual(elsePlans[0].steps.first?.kind, "shell")
        XCTAssertEqual(elsePlans[0].steps.first?.command, "echo fallback")

        // Non-destructive migration from legacy `modules/kuranne/url-hook.toml`
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-auto-urlhook-mig-\(UUID().uuidString)", isDirectory: true)
        let kuranneDir = tempDir.appendingPathComponent("modules/kuranne", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: kuranneDir, withIntermediateDirectories: true)
        let legacyUrlHookURL = kuranneDir.appendingPathComponent("url-hook.toml")
        try """
        enabled = true
        cooldown_ms = 500
        [[rules]]
        id = "r1"
        name = "Coding"
        enabled = true
        trigger = "system.media.play"
        delay = 0.5
        [[rules.then_links]]
        url = "https://example.com/a"
        delay = 0.0
        [[rules.then_links]]
        url = "https://example.com/b"
        delay = 1.0
        """.write(to: legacyUrlHookURL, atomically: true, encoding: .utf8)

        let migratedFromUrlHook = try XCTUnwrap(RustRuntime.migrateLegacyAutomationConfig(configDir: tempDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyUrlHookURL.path))
        XCTAssertFalse(migratedFromUrlHook.allowShellCommands)
        XCTAssertFalse(migratedFromUrlHook.allowUrlTriggers)
        XCTAssertEqual(migratedFromUrlHook.rules.count, 1)
        XCTAssertEqual(migratedFromUrlHook.rules[0].thenActions.map(\.kind), ["wait", "open_url", "wait", "open_url"])

        // Fallback non-destructive migration from legacy `modules/music-hook.toml`
        let tempDir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-auto-mh-mig-\(UUID().uuidString)", isDirectory: true)
        let modulesDir2 = tempDir2.appendingPathComponent("modules", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir2) }
        try FileManager.default.createDirectory(at: modulesDir2, withIntermediateDirectories: true)
        let legacyMusicHookURL = modulesDir2.appendingPathComponent("music-hook.toml")
        try "enabled = true\nplay_url = \"https://example.com/play\"\n".write(to: legacyMusicHookURL, atomically: true, encoding: .utf8)

        let migratedFromMusicHook = try XCTUnwrap(RustRuntime.migrateLegacyAutomationConfig(configDir: tempDir2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyMusicHookURL.path))
        XCTAssertEqual(migratedFromMusicHook.rules.count, 1)
        XCTAssertEqual(migratedFromMusicHook.rules[0].trigger, "system.media.play")

        // Verify arbitrary third-party trigger + generic plugin_conditions round-trip through C ABI.
        let pluginRule = AutomationRuleDTO(
            id: "pomodoro-done",
            name: "Pomodoro Done",
            enabled: true,
            trigger: "alice/pomodoro.finished",
            triggerTarget: "deep-work",
            matchMode: "all",
            conditions: [
                AutomationConditionDTO(kind: "alice/pomodoro.state.running", value: "", negate: true),
                AutomationConditionDTO(kind: "kuranne/workspace-flow.active", value: "coding", negate: false),
            ],
            thenActions: [AutomationStepDTO(kind: "open_url", url: "maitils://kuranne/audio-router/mute")],
            elseActions: [AutomationStepDTO(kind: "open_url", url: "https://example.com/still-busy")]
        )
        let pluginCfg = AutomationConfigDTO(enabled: true, rules: [pluginRule])
        let pluginEv = AutomationEventDTO(trigger: "alice/pomodoro.finished", target: "deep-work")

        let matchedPlans = RustRuntime.evaluateAutomation(
            config: pluginCfg,
            event: pluginEv,
            context: AutomationContextDTO(pluginConditions: [
                "alice/pomodoro.state.running": .bool(false),
                "kuranne/workspace-flow.active": .string("coding"),
            ])
        )
        XCTAssertEqual(matchedPlans.count, 1)
        XCTAssertEqual(matchedPlans[0].branch, "then")
        XCTAssertEqual(matchedPlans[0].steps.first?.url, "maitils://kuranne/audio-router/mute")

        let busyPlans = RustRuntime.evaluateAutomation(
            config: pluginCfg,
            event: pluginEv,
            context: AutomationContextDTO(pluginConditions: [
                "alice/pomodoro.state.running": .bool(true),
                "kuranne/workspace-flow.active": .string("coding"),
            ])
        )
        XCTAssertEqual(busyPlans.count, 1)
        XCTAssertEqual(busyPlans[0].branch, "else")
        XCTAssertEqual(busyPlans[0].steps.first?.url, "https://example.com/still-busy")
    }

    /// Verifies canonical `maitils://<author>/<plugin>/<action>[/<arg>]` URL parsing and `system.power.on_ac` evaluation.
    func testCanonicalPluginURLParsingAndOnACCondition() throws {
        let valid = try XCTUnwrap(MaitilsPluginURL.parse(URL(string: "maitils://kuranne/workspace-flow/enter/coding?source=bar")!))
        XCTAssertEqual(valid.pluginID, "kuranne/workspace-flow")
        XCTAssertEqual(valid.action, "enter")
        XCTAssertEqual(valid.args, ["coding"])
        XCTAssertEqual(valid.query, ["source": "bar"])

        let dev = try XCTUnwrap(MaitilsPluginURL.parse(URL(string: "maitils-dev://alice/pomodoro/start/25")!))
        XCTAssertEqual(dev.pluginID, "alice/pomodoro")
        XCTAssertEqual(dev.action, "start")
        XCTAssertEqual(dev.args, ["25"])

        XCTAssertNil(MaitilsPluginURL.parse(URL(string: "https://kuranne/workspace-flow/enter/coding")!))
        XCTAssertNil(MaitilsPluginURL.parse(URL(string: "maitils://workspace/coding")!))
        XCTAssertNil(MaitilsPluginURL.parse(URL(string: "maitils://kuranne/workspace-flow")!))

        let acRule = AutomationRuleDTO(
            id: "ac-check",
            name: "AC Check",
            enabled: true,
            trigger: "system.app.launch",
            conditions: [AutomationConditionDTO(kind: "system.power.on_ac", value: "", negate: false)],
            thenActions: [AutomationStepDTO(kind: "open_url", url: "https://example.com/ac")],
            elseActions: [AutomationStepDTO(kind: "open_url", url: "https://example.com/battery")]
        )
        let cfg = AutomationConfigDTO(enabled: true, rules: [acRule])
        let ev = AutomationEventDTO(trigger: "system.app.launch")
        let onAC = RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(onAcPower: true))
        XCTAssertEqual(onAC.first?.branch, "then")
        let onBattery = RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(onAcPower: false))
        XCTAssertEqual(onBattery.first?.branch, "else")
    }

    /// Verifies grouped boolean condition expressions (`1 & (2 | 3)`), Rust FFI validation, and condition+step ID reconciliation.
    func testAutomationGroupedConditionExprAndReconciliation() throws {
        let rule = AutomationRuleDTO(
            id: "group",
            name: "Group",
            enabled: true,
            trigger: "system.media.play",
            matchMode: "expr",
            conditionExpr: "1 & (2 | 3)",
            conditions: [
                AutomationConditionDTO(id: "c1", kind: "system.app.running", value: "app.one"),
                AutomationConditionDTO(id: "c2", kind: "system.app.running", value: "app.two"),
                AutomationConditionDTO(id: "c3", kind: "system.app.running", value: "app.three"),
            ],
            thenActions: [AutomationStepDTO(id: "t1", kind: "open_url", url: "https://example.com/then")],
            elseActions: [AutomationStepDTO(id: "e1", kind: "open_url", url: "https://example.com/else")]
        )
        var cfg = AutomationConfigDTO(enabled: true, rules: [rule])
        let ev = AutomationEventDTO(trigger: "system.media.play")

        XCTAssertEqual(
            RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(runningApps: ["app.one", "app.two"])).first?.branch,
            "then"
        )
        XCTAssertEqual(
            RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(runningApps: ["app.one", "app.three"])).first?.branch,
            "then"
        )
        XCTAssertEqual(
            RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(runningApps: ["app.one"])).first?.branch,
            "else"
        )
        XCTAssertEqual(
            RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(runningApps: ["app.two", "app.three"])).first?.branch,
            "else"
        )

        XCTAssertNil(RustRuntime.validateAutomationConditionExpr("1 & (2 | 3)", conditionCount: 3))
        XCTAssertNil(RustRuntime.validateAutomationConditionExpr("(1 or 2) and not 3", conditionCount: 3))
        XCTAssertNotNil(RustRuntime.validateAutomationConditionExpr("0", conditionCount: 3))
        XCTAssertNotNil(RustRuntime.validateAutomationConditionExpr("4", conditionCount: 3))
        XCTAssertNotNil(RustRuntime.validateAutomationConditionExpr("1 & (2 | 3", conditionCount: 3))

        cfg.rules[0].conditionExpr = "1 & (2 | 3"
        XCTAssertTrue(
            RustRuntime.evaluateAutomation(config: cfg, event: ev, context: AutomationContextDTO(runningApps: ["app.one", "app.two"])).isEmpty
        )
        cfg.rules[0].conditionExpr = "1 & (2 | 3)"

        // Simulate reload decoding fresh condition and step UUIDs
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AutomationConfigDTO.self, from: encoded)
        XCTAssertNotEqual(decoded.rules[0].conditions[0].id, "c1")
        XCTAssertNotEqual(decoded.rules[0].thenActions[0].id, "t1")
        XCTAssertTrue(cfg.semanticallyEquals(decoded))
        let reconciled = decoded.reconcilingIDs(from: cfg)
        XCTAssertEqual(reconciled.rules[0].conditions.map(\.id), ["c1", "c2", "c3"])
        XCTAssertEqual(reconciled.rules[0].thenActions.map(\.id), ["t1"])
        XCTAssertEqual(reconciled.rules[0].elseActions.map(\.id), ["e1"])
    }

    /// Verifies `SettingsDescriptionFormatter` inline truncation and `Learn More…` detection across EN/TH text.
    func testSettingsDescriptionFormatterTruncation() {
        let short = "Short helper text."
        let shortResult = SettingsDescriptionFormatter.preview(for: short, maxLength: 96)
        XCTAssertEqual(shortResult.preview, short)
        XCTAssertFalse(shortResult.isTruncated)

        let multiline = "First line summary.\nSecond line detail that stays in popover."
        let multilineResult = SettingsDescriptionFormatter.preview(for: multiline, maxLength: 96)
        XCTAssertEqual(multilineResult.preview, "First line summary.")
        XCTAssertTrue(multilineResult.isTruncated)

        let englishSentence = "Opens the non-activating clipboard popup for quick pasting. Hold Command inside the popup to drag and reorder items."
        let sentenceResult = SettingsDescriptionFormatter.preview(for: englishSentence, maxLength: 96)
        XCTAssertEqual(sentenceResult.preview, "Opens the non-activating clipboard popup for quick pasting.")
        XCTAssertTrue(sentenceResult.isTruncated)

        let englishNoEarlyPeriod = "Configure background scheduling and automatic workspace synchronization behavior across all active monitors without restarting"
        let wordResult = SettingsDescriptionFormatter.preview(for: englishNoEarlyPeriod, maxLength: 96)
        XCTAssertTrue(wordResult.isTruncated)
        XCTAssertTrue(wordResult.preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(wordResult.preview.count, 97)
        XCTAssertFalse(wordResult.preview.contains("restar…"))

        let thaiLong = "อนุญาตให้แอพหรือลิงก์ภายนอกเรียกใช้การทำงานของปลั๊กอินได้โดยตรงผ่านระบบลิงก์ภายในเครื่องและปิดไว้เป็นค่าเริ่มต้นเพื่อความปลอดภัยสูงสุด"
        let thaiResult = SettingsDescriptionFormatter.preview(for: thaiLong, maxLength: 96)
        XCTAssertTrue(thaiResult.isTruncated)
        XCTAssertTrue(thaiResult.preview.hasSuffix("…"))
        XCTAssertGreaterThanOrEqual(thaiResult.preview.count, 90)
        XCTAssertLessThanOrEqual(thaiResult.preview.count, 97)
    }

    /// Verifies Zen/Gecko browser recognition, host extraction, and `mozLz40\0` sessionstore decoding.
    func testBrowserSupportZenAndGeckoMozLz4Decoding() throws {
        XCTAssertTrue(BrowserSupport.isSupportedBrowser("app.zen-browser.zen"))
        XCTAssertTrue(BrowserSupport.isSupportedBrowser("org.mozilla.firefox"))
        XCTAssertTrue(BrowserSupport.isSupportedBrowser("com.apple.Safari"))
        XCTAssertFalse(BrowserSupport.isSupportedBrowser("com.apple.finder"))

        XCTAssertEqual(BrowserSupport.extractHost(from: "https://www.youtube.com/watch?v=abc"), "www.youtube.com")
        XCTAssertEqual(BrowserSupport.extractHost(from: "youtube.com/watch?v=abc"), "youtube.com")
        XCTAssertEqual(BrowserSupport.extractHost(from: "localhost:3000/dashboard"), "localhost")
        XCTAssertNil(BrowserSupport.extractHost(from: "not a url"))
        XCTAssertNil(BrowserSupport.extractHost(from: "about:config"))

        let sessionObj: [String: Any] = [
            "selectedWindow": 1,
            "windows": [
                [
                    "selected": 2,
                    "tabs": [
                        ["index": 1, "entries": [["url": "https://example.com/first"]]],
                        ["index": 2, "entries": [["url": "https://example.com/old"], ["url": "https://www.youtube.com/watch?v=zen"]]],
                    ],
                ]
            ],
        ]
        let rawJSON = try JSONSerialization.data(withJSONObject: sessionObj)
        let dstCapacity = rawJSON.count + 256
        var compressed = Data(count: dstCapacity)
        let compressedSize = compressed.withUnsafeMutableBytes { dstPtr in
            rawJSON.withUnsafeBytes { srcPtr in
                compression_encode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!,
                    dstCapacity,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!,
                    rawJSON.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        XCTAssertGreaterThan(compressedSize, 0)
        compressed.count = compressedSize

        var mozLz4 = Data("mozLz40\0".utf8)
        var sizeLE = UInt32(rawJSON.count).littleEndian
        withUnsafeBytes(of: &sizeLE) { mozLz4.append(contentsOf: $0) }
        mozLz4.append(compressed)

        XCTAssertEqual(
            BrowserSupport.decodeMozLz4SessionURL(from: mozLz4),
            "https://www.youtube.com/watch?v=zen"
        )
        XCTAssertNil(BrowserSupport.decodeMozLz4SessionURL(from: Data("invalid".utf8)))
    }

    /// Verifies `app_command` DTO round-trip, `system.app.property`, and parameterized `plugin_conditions`.
    func testAutomationAppCommandAndParameterizedConditions() throws {
        let step = AutomationStepDTO(
            id: "s1",
            kind: "app_command",
            params: ["level": .int(50)],
            name: "sound volume",
            bundleID: "com.spotify.client",
            operation: "set_property",
            directValue: "50"
        )
        let rule = AutomationRuleDTO(
            id: "app-cmd-rule",
            name: "App Command Rule",
            enabled: true,
            trigger: "system.manual",
            matchMode: "all",
            conditions: [
                AutomationConditionDTO(kind: "system.app.property", value: "com.spotify.client|player state|playing"),
                AutomationConditionDTO(kind: "kuranne/menu-action.menu.checked", value: "File > Auto Save"),
            ],
            thenActions: [step],
            elseActions: [AutomationStepDTO(kind: "notify", title: "Skipped")]
        )
        let cfg = AutomationConfigDTO(enabled: true, rules: [rule])
        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(AutomationConfigDTO.self, from: encoded)
        XCTAssertTrue(cfg.semanticallyEquals(decoded))
        XCTAssertEqual(decoded.rules[0].thenActions[0].bundleID, "com.spotify.client")
        XCTAssertEqual(decoded.rules[0].thenActions[0].operation, "set_property")
        XCTAssertEqual(decoded.rules[0].thenActions[0].directValue, "50")

        let ev = AutomationEventDTO(trigger: "system.manual", target: "app-cmd-rule")
        let thenPlans = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(
                pluginConditions: ["kuranne/menu-action.menu.checked::File > Auto Save": .bool(true)],
                appProperties: ["com.spotify.client|player state": "Playing"]
            )
        )
        XCTAssertEqual(thenPlans.first?.branch, "then")
        XCTAssertEqual(thenPlans.first?.steps.first?.kind, "app_command")
        XCTAssertEqual(thenPlans.first?.steps.first?.operation, "set_property")

        let elsePlans = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(
                pluginConditions: ["kuranne/menu-action.menu.checked::File > Auto Save": .bool(true)],
                appProperties: ["com.spotify.client|player state": "paused"]
            )
        )
        XCTAssertEqual(elsePlans.first?.branch, "else")
    }

    /// Verifies `MenuBarGestureMath` scroll/hover/divider guards and `kuranne/menu-bar` Automation round-trip.
    func testMenuBarGestureMathAndAutomationIntegration() throws {
        // Natural scrolling ON (isDirectionInvertedFromDevice = true): positive deltaY is physical swipe DOWN -> show.
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: 10,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: true,
                isMomentum: false,
                invertUserDirection: false
            ),
            .show
        )
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: -10,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: true,
                isMomentum: false,
                invertUserDirection: false
            ),
            .hide
        )
        // Natural scrolling OFF: negative deltaY is physical swipe DOWN -> show.
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: -8,
                isDirectionInvertedFromDevice: false,
                hasPreciseDeltas: true,
                isMomentum: false,
                invertUserDirection: false
            ),
            .show
        )
        // User invert flips direction.
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: 10,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: true,
                isMomentum: false,
                invertUserDirection: true
            ),
            .hide
        )
        // Momentum events and small trackpad jitters are ignored.
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: 20,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: true,
                isMomentum: true,
                invertUserDirection: false
            ),
            .none
        )
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: 3,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: true,
                isMomentum: false,
                invertUserDirection: false
            ),
            .none
        )
        // Notched mouse wheel uses threshold 1.0.
        XCTAssertEqual(
            MenuBarGestureMath.scrollIntent(
                deltaY: 1.0,
                isDirectionInvertedFromDevice: true,
                hasPreciseDeltas: false,
                isMomentum: false,
                invertUserDirection: false
            ),
            .show
        )

        // Menu bar strip hit-testing (standard + auto-hidden fallback when visibleFrame == screenFrame).
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        XCTAssertTrue(MenuBarGestureMath.isPointInMenuBar(point: CGPoint(x: 1200, y: 965), screenFrame: screen, visibleFrame: visible))
        XCTAssertFalse(MenuBarGestureMath.isPointInMenuBar(point: CGPoint(x: 1200, y: 900), screenFrame: screen, visibleFrame: visible))
        XCTAssertTrue(MenuBarGestureMath.isPointInMenuBar(point: CGPoint(x: 1200, y: 960), screenFrame: screen, visibleFrame: screen))

        // Allowlist calculation hides matching bundle IDs case-insensitively and always keeps the host app.
        let allowed = MenuBarGestureMath.allowedBundleIDs(
            runningBundleIDs: [
                "com.apple.controlcenter",
                "com.cloudflare.1dot1dot1dot1.macos",
                "com.spotify.client",
                "com.spotify.client",
                "local.kuranne.Maitils.dev",
            ],
            hiddenBundleIDs: [
                "COM.CLOUDFLARE.1dot1dot1dot1.macos",
                "local.kuranne.Maitils.dev",
            ],
            hostBundleID: "local.kuranne.Maitils.dev"
        )
        XCTAssertEqual(
            allowed,
            [
                "com.apple.controlcenter",
                "com.spotify.client",
                "local.kuranne.Maitils.dev",
            ]
        )
        XCTAssertEqual(MenuBarNativeBridge.allSystemItemIDs.count, 256)
        XCTAssertTrue(MenuBarNativeBridge.isAvailable)

        // Control Center Chrono controls parser: malformed data returns empty; valid archive extracts extensionBundleIdentifier.
        XCTAssertTrue(MenuBarControlsReader.parse(configuration: Data("not-json".utf8)).isEmpty)
        XCTAssertTrue(MenuBarControlsReader.parse(configuration: Data(#"{"Controls":[{"ControlIdentity":"%%%"}]}"#.utf8)).isEmpty)

        let archiver = NSKeyedArchiver(requiringSecureCoding: false)
        archiver.setClassName("CHSControlIdentity", for: TestCtrlID.self)
        archiver.setClassName("CHSExtensionIdentity", for: TestExtID.self)
        archiver.encode(TestCtrlID(TestExtID("com.apple.controls.display")), forKey: NSKeyedArchiveRootObjectKey)
        archiver.finishEncoding()
        let payload: [String: Any] = [
            "Controls": [
                ["DisplayName": "Dark Mode", "ControlIdentity": archiver.encodedData.base64EncodedString()],
                ["DisplayName": "Dark Mode Dup", "ControlIdentity": archiver.encodedData.base64EncodedString()],
            ]
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        XCTAssertEqual(MenuBarControlsReader.parse(configuration: payloadData), ["com.apple.controls.display"])

        // Automation rule checking `kuranne/menu-bar.state.hidden` and invoking `show`/`hide`.
        let rule = AutomationRuleDTO(
            id: "reveal-menu-bar",
            name: "Reveal Menu Bar",
            enabled: true,
            trigger: "system.manual",
            matchMode: "all",
            conditions: [AutomationConditionDTO(kind: "kuranne/menu-bar.state.hidden", value: "", negate: false)],
            thenActions: [AutomationStepDTO(kind: "plugin_action", pluginID: "kuranne/menu-bar", action: "show")],
            elseActions: [AutomationStepDTO(kind: "plugin_action", pluginID: "kuranne/menu-bar", action: "hide")]
        )
        let cfg = AutomationConfigDTO(enabled: true, rules: [rule])
        let ev = AutomationEventDTO(trigger: "system.manual", target: "reveal-menu-bar")

        let whenHidden = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(pluginConditions: ["kuranne/menu-bar.state.hidden": .bool(true)])
        )
        XCTAssertEqual(whenHidden.first?.branch, "then")
        XCTAssertEqual(whenHidden.first?.steps.first?.action, "show")

        let whenVisible = RustRuntime.evaluateAutomation(
            config: cfg,
            event: ev,
            context: AutomationContextDTO(pluginConditions: ["kuranne/menu-bar.state.hidden": .bool(false)])
        )
        XCTAssertEqual(whenVisible.first?.branch, "else")
        XCTAssertEqual(whenVisible.first?.steps.first?.action, "hide")
    }

    func testWindowPolicyClampedFrameSize() {
        let minSize = NSSize(width: 780, height: 500)
        XCTAssertEqual(
            MaitilsWindowPolicy.clampedFrameSize(proposed: NSSize(width: 400, height: 300), minimum: minSize),
            minSize
        )
        XCTAssertEqual(
            MaitilsWindowPolicy.clampedFrameSize(proposed: NSSize(width: 600, height: 700), minimum: minSize),
            NSSize(width: 780, height: 700)
        )
        XCTAssertEqual(
            MaitilsWindowPolicy.clampedFrameSize(proposed: NSSize(width: 1024, height: 680), minimum: minSize),
            NSSize(width: 1024, height: 680)
        )
    }

    func testWindowPolicyActivationPolicy() {
        XCTAssertEqual(
            MaitilsWindowPolicy.activationPolicy(isMainWindowVisible: true, keepDockIconWhenClosed: false),
            .regular
        )
        XCTAssertEqual(
            MaitilsWindowPolicy.activationPolicy(isMainWindowVisible: true, keepDockIconWhenClosed: true),
            .regular
        )
        XCTAssertEqual(
            MaitilsWindowPolicy.activationPolicy(isMainWindowVisible: false, keepDockIconWhenClosed: false),
            .accessory
        )
        XCTAssertEqual(
            MaitilsWindowPolicy.activationPolicy(isMainWindowVisible: false, keepDockIconWhenClosed: true),
            .regular
        )
    }

    @MainActor
    func testWindowTeardownReleasesHostingController() {
        weak var weakHost: NSHostingController<Text>?

        autoreleasepool {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let hosting = NSHostingController(rootView: Text("Teardown Check"))
            hosting.sizingOptions = []
            weakHost = hosting
            window.contentViewController = hosting

            XCTAssertNotNil(weakHost)
            window.toolbar = nil
            window.contentViewController = nil
        }

        XCTAssertNil(weakHost, "Expected NSHostingController to deallocate after clearing toolbar and contentViewController")
    }

    func testWindowPolicyConstrainedFrame() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minSize = NSSize(width: 780, height: 500)

        // Window stranded on a detached monitor is pulled back inside the visible frame.
        let offscreen = NSRect(x: 2400, y: 1200, width: 820, height: 580)
        let clampedOffscreen = MaitilsWindowPolicy.constrainedFrame(offscreen, within: screen, minimumSize: minSize)
        XCTAssertEqual(clampedOffscreen.origin.x, 1440 - 820)
        XCTAssertEqual(clampedOffscreen.origin.y, 900 - 580)
        XCTAssertEqual(clampedOffscreen.size, NSSize(width: 820, height: 580))

        // Oversized window shrinks to fit smaller display, and undersized window grows to minimum.
        let tinyScreen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let huge = NSRect(x: -50, y: -50, width: 1200, height: 900)
        let clampedHuge = MaitilsWindowPolicy.constrainedFrame(huge, within: tinyScreen, minimumSize: minSize)
        XCTAssertEqual(clampedHuge, NSRect(x: 0, y: 0, width: 800, height: 600))

        let tooSmall = NSRect(x: 100, y: 100, width: 400, height: 300)
        let clampedSmall = MaitilsWindowPolicy.constrainedFrame(tooSmall, within: screen, minimumSize: minSize)
        XCTAssertEqual(clampedSmall, NSRect(x: 100, y: 100, width: 780, height: 500))
    }

    func testDiagnosticsRedactorMasksPathsAndSecrets() {
        let sample = """
        Config: /Users/alice/.config/maitils/general.toml
        Registry: https://private.example.com/catalog.json?token=supersecret123
        Official: https://github.com/kuranne/maitils/releases/download/v0.8.0/catalog.json
        Auth: Bearer abcdef1234567890
        Key: api_key=my_hidden_key_value
        """
        let redacted = MaitilsDiagnosticsRedactor.redact(
            sample,
            homeDirectory: "/Users/alice",
            username: "alice"
        )
        XCTAssertFalse(redacted.contains("/Users/alice"))
        XCTAssertFalse(redacted.contains("supersecret123"))
        XCTAssertFalse(redacted.contains("abcdef1234567890"))
        XCTAssertFalse(redacted.contains("my_hidden_key_value"))
        XCTAssertTrue(redacted.contains("~/.config/maitils/general.toml"))
        XCTAssertTrue(redacted.contains("https://private.example.com/catalog.json?<redacted>"))
        XCTAssertTrue(redacted.contains("https://github.com/kuranne/maitils/releases/download/v0.8.0/catalog.json"))
        XCTAssertTrue(redacted.contains("Bearer <redacted>"))
        XCTAssertTrue(redacted.contains("api_key=<redacted>"))
    }

    func testDiagnosticsReportBuilderProducesRedactedMarkdown() {
        let input = MaitilsDiagnosticsInput(
            appVersion: "0.8.0",
            buildNumber: "1",
            channel: "dev",
            macOSVersion: "27.3.1",
            architecture: "arm64",
            accessibilityGranted: true,
            configDir: "/Users/bob/.config/maitils-dev",
            pluginsDir: "/Users/bob/.local/share/maitils-dev/plugins",
            registryURLs: [
                "https://github.com/kuranne/maitils/releases/latest/download/catalog.json",
                "https://custom.example.org/plugins.json?key=secret99",
            ],
            installedPlugins: [
                MaitilsDiagnosticsPluginEntry(id: "kuranne/automation", version: "0.5.0", enabled: true, abiVersion: 4),
            ],
            loadErrors: ["kuranne/broken": "Failed loading /Users/bob/libbroken.dylib"],
            quarantinedIDs: ["kuranne/broken"]
        )
        let report = MaitilsDiagnosticsReport.build(input, homeDirectory: "/Users/bob", username: "bob")
        XCTAssertTrue(report.contains("0.8.0"))
        XCTAssertTrue(report.contains("kuranne/automation"))
        XCTAssertTrue(report.contains("v4"))
        XCTAssertTrue(report.contains("~/.config/maitils-dev"))
        XCTAssertTrue(report.contains("https://custom.example.org/plugins.json?<redacted>"))
        XCTAssertFalse(report.contains("/Users/bob"))
        XCTAssertFalse(report.contains("secret99"))
    }

    func testAppUpdateCheckerSemverAndURLValidation() {
        XCTAssertEqual(AppUpdateChecker.normalizeVersion("v0.10.2-beta.1+build7"), "0.10.2")
        XCTAssertEqual(AppUpdateChecker.compareSemver("0.9.0", "0.10.0"), .orderedAscending)
        XCTAssertEqual(AppUpdateChecker.compareSemver("v1.0", "1.0.0"), .orderedSame)
        XCTAssertTrue(AppUpdateChecker.isNewerVersion("v0.10.0", than: "0.9.0"))
        XCTAssertFalse(AppUpdateChecker.isNewerVersion("0.9.0", than: "0.9.0"))
        XCTAssertFalse(AppUpdateChecker.isNewerVersion("0.8.9", than: "0.9.0"))

        XCTAssertTrue(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://github.com/kuranne/maitils/releases/download/v1.0.0/Maitils-v1.0.0-macos-arm64.tar.gz")!))
        XCTAssertTrue(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://objects.githubusercontent.com/some/asset")!))
        XCTAssertFalse(AppUpdateChecker.isAllowedDownloadURL(URL(string: "http://github.com/kuranne/maitils/releases/download/v1.0.0/a.tar.gz")!))
        XCTAssertFalse(AppUpdateChecker.isAllowedDownloadURL(URL(string: "https://evil.example.com/Maitils.tar.gz")!))
    }

    func testAppUpdateCheckerParsesReleaseJSONAndChecksums() {
        let validHash = String(repeating: "a", count: 64)
        let json = """
        {
          "tag_name": "v1.0.0",
          "html_url": "https://github.com/kuranne/maitils/releases/tag/v1.0.0",
          "body": "Initial stable release",
          "assets": [
            {
              "name": "Maitils-v1.0.0-macos-arm64.tar.gz",
              "browser_download_url": "https://github.com/kuranne/maitils/releases/download/v1.0.0/Maitils-v1.0.0-macos-arm64.tar.gz"
            },
            {
              "name": "Maitils-v1.0.0-macos-arm64.dmg",
              "browser_download_url": "https://github.com/kuranne/maitils/releases/download/v1.0.0/Maitils-v1.0.0-macos-arm64.dmg"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/kuranne/maitils/releases/download/v1.0.0/SHA256SUMS.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        let parsed = AppUpdateChecker.parseGitHubReleaseJSON(json, arch: "arm64")
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.version, "1.0.0")
        XCTAssertEqual(parsed?.tagName, "v1.0.0")
        XCTAssertEqual(parsed?.archiveAssetName, "Maitils-v1.0.0-macos-arm64.tar.gz")
        XCTAssertNotNil(parsed?.dmgDownloadURL)
        XCTAssertNotNil(parsed?.checksumsURL)

        let sums = """
        \(String(repeating: "b", count: 64))  catalog.json
        \(validHash)  Maitils-v1.0.0-macos-arm64.tar.gz
        """
        XCTAssertEqual(
            AppUpdateChecker.parseChecksum(forFilename: "Maitils-v1.0.0-macos-arm64.tar.gz", from: sums),
            validHash
        )
        XCTAssertNil(AppUpdateChecker.parseChecksum(forFilename: "missing.tar.gz", from: sums))
        XCTAssertNil(AppUpdateChecker.parseChecksum(forFilename: "bad.tar.gz", from: "not-a-hash  bad.tar.gz"))

        // Reject releases with disallowed archive host.
        let evilJSON = """
        {
          "tag_name": "v1.0.1",
          "html_url": "https://github.com/kuranne/maitils/releases/tag/v1.0.1",
          "assets": [
            {
              "name": "Maitils-v1.0.1-macos-arm64.tar.gz",
              "browser_download_url": "https://evil.example.com/Maitils-v1.0.1-macos-arm64.tar.gz"
            }
          ]
        }
        """.data(using: .utf8)!
        XCTAssertNil(AppUpdateChecker.parseGitHubReleaseJSON(evilJSON, arch: "arm64"))
    }

    func testEditableListEventsEffectsAndAsciiOnlyDecoding() throws {
        // Open capability-ID editable_list payload without ascii_only defaults cleanly to false.
        let listJSON = """
        {
          "kind": "maitils.ui.editable_list/1",
          "payload": {
            "id": "keywords",
            "empty_placeholder": "None",
            "icon": "magnifyingglass",
            "add_prompt": "Add...",
            "items": ["foo", "bar"]
          }
        }
        """.data(using: .utf8)!
        let decodedList = try JSONDecoder().decode(PluginUiRowDTO.self, from: listJSON)
        if case .editableList(_, _, _, _, _, _, let asciiOnly, let items) = decodedList {
            XCTAssertFalse(asciiOnly)
            XCTAssertEqual(items, ["foo", "bar"])
        } else {
            return XCTFail("Expected editableList row")
        }

        let editData = try JSONEncoder().encode(
            PluginUiEventDTO.editListItem(id: "ignored_apps", oldValue: "a", newValue: "b")
        )
        let editObj = try JSONSerialization.jsonObject(with: editData) as? [String: Any]
        XCTAssertEqual(editObj?["kind"] as? String, "maitils.event.edit_list_item/1")
        let editPayload = editObj?["payload"] as? [String: Any]
        XCTAssertEqual(editPayload?["old_value"] as? String, "a")
        XCTAssertEqual(editPayload?["new_value"] as? String, "b")

        let moveData = try JSONEncoder().encode(
            PluginUiEventDTO.moveListItem(id: "ignored_apps", fromIndex: 0, toIndex: 2)
        )
        let moveObj = try JSONSerialization.jsonObject(with: moveData) as? [String: Any]
        XCTAssertEqual(moveObj?["kind"] as? String, "maitils.event.move_list_item/1")
        let movePayload = moveObj?["payload"] as? [String: Any]
        XCTAssertEqual(movePayload?["from_index"] as? Int, 0)
        XCTAssertEqual(movePayload?["to_index"] as? Int, 2)

        let replaceJSON = """
        {"kind":"maitils.effect.list_replace/1","payload":{"key":"ignored_apps","old_value":"old","new_value":"new"}}
        """.data(using: .utf8)!
        XCTAssertEqual(
            try JSONDecoder().decode(PluginHostEffectDTO.self, from: replaceJSON),
            .listReplace(key: "ignored_apps", oldValue: "old", newValue: "new")
        )

        let moveJSON = """
        {"kind":"maitils.effect.list_move/1","payload":{"key":"ignored_apps","from_index":1,"to_index":0}}
        """.data(using: .utf8)!
        XCTAssertEqual(
            try JSONDecoder().decode(PluginHostEffectDTO.self, from: moveJSON),
            .listMove(key: "ignored_apps", fromIndex: 1, toIndex: 0)
        )
    }

    /// Verifies `WorkspaceOverrideContributionDTO` decodes optional `dynamic_source` cleanly.
    func testWorkspaceOverrideDynamicSourceDecoding() throws {
        let staticJSON = """
        {
          "id": "demo/plugin.mode",
          "label": "Mode",
          "group": "Audio",
          "restore_mode": "temporary",
          "default_value": "keep",
          "options": [{ "value": "keep", "label": "Keep" }]
        }
        """.data(using: .utf8)!
        let staticDTO = try JSONDecoder().decode(WorkspaceOverrideContributionDTO.self, from: staticJSON)
        XCTAssertNil(staticDTO.dynamicSource)

        let dynamicJSON = """
        {
          "id": "kuranne/audio-router.output",
          "label": "Audio Output",
          "group": "Audio",
          "restore_mode": "snapshot_stack",
          "default_value": "keep",
          "options": [{ "value": "keep", "label": "Keep Current" }],
          "dynamic_source": "kuranne/audio-router.outputs"
        }
        """.data(using: .utf8)!
        let dynamicDTO = try JSONDecoder().decode(WorkspaceOverrideContributionDTO.self, from: dynamicJSON)
        XCTAssertEqual(dynamicDTO.dynamicSource, "kuranne/audio-router.outputs")
        XCTAssertEqual(dynamicDTO.restoreMode, "snapshot_stack")
    }

    func testSecurityValidatorsForSdefLibraryAndExternalURL() throws {
        // MAC-06: AppleScript identifier allowlist
        XCTAssertTrue(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("play"))
        XCTAssertTrue(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("player state"))
        XCTAssertTrue(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("set_volume-2"))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier(""))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("play\" & do shell script \"id\""))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("play\nend tell"))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("play;quit"))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier("1bad"))
        XCTAssertFalse(MaitilsSecurityValidators.isSafeAppleScriptIdentifier(String(repeating: "a", count: 65)))

        // MAC-03: Canonical bundle library containment
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("maitils-sec-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("demo.maitilsplugin")
        let macosDir = bundle.appendingPathComponent("Contents/MacOS")
        let outsideDir = root.appendingPathComponent("outside")
        try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let validLib = macosDir.appendingPathComponent("libdemo.dylib")
        try Data("ok".utf8).write(to: validLib)
        let outsideLib = outsideDir.appendingPathComponent("evil.dylib")
        try Data("evil".utf8).write(to: outsideLib)
        let symlinkEscape = macosDir.appendingPathComponent("escape.dylib")
        try fm.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideLib)

        XCTAssertNotNil(
            MaitilsSecurityValidators.resolveCanonicalBundleLibrary(
                bundlePath: bundle.path,
                libraryName: "libdemo.dylib"
            )
        )
        XCTAssertNil(
            MaitilsSecurityValidators.resolveCanonicalBundleLibrary(
                bundlePath: bundle.path,
                libraryName: "escape.dylib"
            )
        )
        XCTAssertNil(
            MaitilsSecurityValidators.resolveCanonicalBundleLibrary(
                bundlePath: bundle.path,
                libraryName: "../outside/evil.dylib"
            )
        )
        XCTAssertNil(
            MaitilsSecurityValidators.resolveCanonicalBundleLibrary(
                bundlePath: bundle.path,
                libraryName: "/etc/passwd"
            )
        )

        // MAC-04: External web URL scheme allowlist
        XCTAssertTrue(MaitilsSecurityValidators.isAllowedExternalWebURL(URL(string: "https://example.com")!))
        XCTAssertTrue(MaitilsSecurityValidators.isAllowedExternalWebURL(URL(string: "http://localhost:3000")!))
        XCTAssertFalse(MaitilsSecurityValidators.isAllowedExternalWebURL(URL(string: "file:///Applications/Terminal.app")!))
        XCTAssertFalse(MaitilsSecurityValidators.isAllowedExternalWebURL(URL(string: "ssh://host")!))

        // MAC-05: Workspace & Dock profile ID slug validation and containment
        XCTAssertTrue(MaitilsSecurityValidators.isValidProfileSlug("coding-mode"))
        XCTAssertTrue(MaitilsSecurityValidators.isValidProfileSlug("work_2"))
        XCTAssertFalse(MaitilsSecurityValidators.isValidProfileSlug("../general"))
        XCTAssertFalse(MaitilsSecurityValidators.isValidProfileSlug("a/b"))
        XCTAssertFalse(MaitilsSecurityValidators.isValidProfileSlug(""))
        let wsBase = root.appendingPathComponent("workspaces", isDirectory: true)
        XCTAssertNotNil(MaitilsSecurityValidators.safeChildFileURL(baseDir: wsBase, id: "coding-mode", ext: "toml"))
        XCTAssertNil(MaitilsSecurityValidators.safeChildFileURL(baseDir: wsBase, id: "../general", ext: "toml"))

        // MAC-01: tar -tvzf pre-validation & Team ID extraction
        let safeListing = """
        drwxr-xr-x  0 user staff       0 Jan  1 16:36 Maitils.app/
        -rwxr-xr-x  0 user staff    1234 Jan  1 16:36 Maitils.app/Contents/MacOS/Maitils
        -rw-r--r--  0 user staff      42 Jan  1 16:36 Maitils.app/Contents/Resources/App Icon.icns
        """
        XCTAssertTrue(MaitilsSecurityValidators.validateTarListing(safeListing))
        let symlinkListing = """
        drwxr-xr-x  0 user staff       0 Jan  1 16:36 Maitils.app/
        lrwxr-xr-x  0 user staff       0 Jan  1 16:36 Maitils.app/Contents/evil -> /etc/passwd
        """
        XCTAssertFalse(MaitilsSecurityValidators.validateTarListing(symlinkListing))
        let traversalListing = """
        -rw-r--r--  0 user staff      42 Jan  1 16:36 Maitils.app/../../evil.txt
        """
        XCTAssertFalse(MaitilsSecurityValidators.validateTarListing(traversalListing))
        let absListing = """
        -rw-r--r--  0 user staff      42 Jan  1 16:36 /tmp/evil.txt
        """
        XCTAssertFalse(MaitilsSecurityValidators.validateTarListing(absListing))
        XCTAssertFalse(MaitilsSecurityValidators.validateTarListing(safeListing, maxEntries: 2))

        XCTAssertEqual(
            MaitilsSecurityValidators.extractTeamIdentifier(fromCodesignOutput: "Authority=Developer ID\nTeamIdentifier=AB12CD34EF\n"),
            "AB12CD34EF"
        )
        XCTAssertNil(
            MaitilsSecurityValidators.extractTeamIdentifier(fromCodesignOutput: "Signature=adhoc\nTeamIdentifier=not set\n")
        )

        // MAC-01: Post-extraction disk tree audit
        let cleanExtract = root.appendingPathComponent("clean-extract", isDirectory: true)
        let cleanApp = cleanExtract.appendingPathComponent("Maitils.app/Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: cleanApp, withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: cleanApp.appendingPathComponent("Maitils"))
        XCTAssertTrue(MaitilsSecurityValidators.validateExtractedAppTree(at: cleanExtract))
        XCTAssertFalse(MaitilsSecurityValidators.validateExtractedAppTree(at: cleanExtract, maxEntries: 1))

        let badExtract = root.appendingPathComponent("bad-extract", isDirectory: true)
        try fm.createDirectory(at: badExtract, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: badExtract.appendingPathComponent("link"), withDestinationURL: outsideLib)
        XCTAssertFalse(MaitilsSecurityValidators.validateExtractedAppTree(at: badExtract))

        // M-04: Host UI capability registration via additive plugins vtable field
        let cfgDir = root.appendingPathComponent("cfg", isDirectory: true)
        try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        if let rt = RustRuntime(configDir: cfgDir.path) {
            XCTAssertTrue(rt.setSupportedUIKinds(["maitils.ui.section/1", "maitils.ui.toggle/1"]))
        } else {
            XCTFail("Failed to initialize RustRuntime for UI caps test")
        }
    }
}

@objc(MaitilsTestExtID)
private final class TestExtID: NSObject, NSCoding {
    let value: String
    init(_ value: String) { self.value = value }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(value, forKey: "extensionBundleIdentifier")
    }
}

@objc(MaitilsTestCtrlID)
private final class TestCtrlID: NSObject, NSCoding {
    let ext: TestExtID
    init(_ ext: TestExtID) { self.ext = ext }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        coder.encode(ext, forKey: "extId")
    }
}
