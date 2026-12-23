import Foundation
import XCTest
@testable import MaitilsBridge

/// Black-box tests exercising the compiled Rust `maitils-ffi` static library and live watcher from Swift.
final class MaitilsFFIBridgeTests: XCTestCase {
    /// Verifies per-module TOML files, whitelist mutations, generic links, browser lookup, and immediate reload.
    func testFFIRoundTripAndImmediateReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-ffi-swift-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("general.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("modules/music-action.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("modules/superkey.toml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("modules/clipboard.toml").path))

        let initialState = try XCTUnwrap(runtime.getState())
        XCTAssertEqual(initialState.descriptors.map(\.id), ["music-action", "superkey", "clipboard"])
        XCTAssertEqual(initialState.clipboardConfig.popupHotkey.display, "⌥V")
        XCTAssertEqual(initialState.clipboardConfig.fifoPasteHotkey.display, "⌥⇧V")

        let addedSite = try XCTUnwrap(runtime.addWebsite("https://YouTube.com/watch?v=123"))
        XCTAssertTrue(addedSite.ok)
        XCTAssertTrue(addedSite.changed)

        let chromePlay = #"{"payload":{"bundleIdentifier":"com.google.Chrome","playing":true}}"#
        var genericConfig = addedSite.state.muactlnConfig
        genericConfig.playURL = "shortcuts://run-shortcut?name=Focus"
        genericConfig.requiredRunningApps = ["app.example.target"]
        let saved = try XCTUnwrap(runtime.saveMuactlnConfig(genericConfig))
        XCTAssertTrue(saved.ok)

        _ = runtime.processMediaLine(
            rawMediaJSON: chromePlay,
            localizedNames: [],
            browserTabURL: "https://www.youtube.com/watch?v=123"
        )

        let musicActionURL = tempDir.appendingPathComponent("modules/music-action.toml")
        let diskText = try String(contentsOf: musicActionURL, encoding: .utf8)
        let editedText = diskText.replacingOccurrences(
            of: "shortcuts://run-shortcut?name=Focus",
            with: "https://example.com/instant-reload"
        )
        try editedText.write(to: musicActionURL, atomically: true, encoding: .utf8)

        let reloaded = try XCTUnwrap(runtime.reloadConfig())
        XCTAssertEqual(
            reloaded.decision,
            .schedule(
                url: "https://example.com/instant-reload",
                delayMs: 0,
                label: "Playing (youtube.com)",
                requiresAnyRunningApps: ["app.example.target"]
            )
        )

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
        if case .paste(let entry, _, _) = runtime.fifoPasteNext() {
            XCTAssertEqual(entry.preview, "one")
        } else { XCTFail("Expected one") }
        _ = idTwo
    }

    /// Verifies `ConfigFileWatcher` + `MuactlnController` detects external edits automatically.
    @MainActor
    func testLiveConfigWatcherAppliesExternalEditsAutomatically() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-watcher-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        let controller = MuactlnController(
            runtime: runtime,
            autoStartStream: false,
            watchConfigFiles: true
        )
        defer { controller.shutdown() }

        let musicActionURL = URL(fileURLWithPath: controller.muactlnConfigPath)
        let original = try String(contentsOf: musicActionURL, encoding: .utf8)
        let modified = original
            .replacingOccurrences(
                of: "play_url = \"\"",
                with: "play_url = \"https://example.com/watched\""
            )
            .replacingOccurrences(of: "play_delay = 3.0", with: "play_delay = 1.25")
        try modified.write(to: musicActionURL, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if controller.playURL == "https://example.com/watched" && controller.playDelay == 1.25 {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(controller.playURL, "https://example.com/watched")
        XCTAssertEqual(controller.playDelay, 1.25)
    }
}
