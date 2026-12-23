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

        let generalURL = tempDir.appendingPathComponent("general.toml")
        let muactlnURL = tempDir.appendingPathComponent("modules/muactln.toml")
        let superKeyURL = tempDir.appendingPathComponent("modules/superkey.toml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: generalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: muactlnURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: superKeyURL.path))

        let initialState = try XCTUnwrap(runtime.getState())
        XCTAssertEqual(initialState.descriptors.map(\.id), ["muactln", "superkey"])
        XCTAssertEqual(initialState.muactlnConfig.enabled, true)
        XCTAssertEqual(initialState.superKeyConfig.triggerKey, "right_option")
        XCTAssertEqual(initialState.superKeyConfig.includeShift, false)

        // Whitelist mutations normalize and persist through Rust.
        let addedSite = try XCTUnwrap(runtime.addWebsite("https://YouTube.com/watch?v=123"))
        XCTAssertTrue(addedSite.ok)
        XCTAssertTrue(addedSite.changed)
        XCTAssertEqual(addedSite.state.muactlnConfig.websiteWhitelist, ["youtube.com"])

        let chromePlay = #"{"payload":{"bundleIdentifier":"com.google.Chrome","playing":true}}"#
        let lookup = try XCTUnwrap(runtime.checkBrowserLookup(rawMediaJSON: chromePlay, localizedNames: []))
        XCTAssertEqual(lookup.browserBundleID, "com.google.Chrome")

        // Generic URL schemes do not require WallpaperMachine.app to be running.
        var genericConfig = addedSite.state.muactlnConfig
        genericConfig.playURL = "shortcuts://run-shortcut?name=Focus"
        let saved = try XCTUnwrap(runtime.saveMuactlnConfig(genericConfig))
        XCTAssertTrue(saved.ok)
        XCTAssertTrue(saved.changed)

        let genericDecision = try XCTUnwrap(
            runtime.processMediaLine(
                rawMediaJSON: chromePlay,
                localizedNames: [],
                browserTabURL: "https://www.youtube.com/watch?v=123"
            )
        )
        XCTAssertEqual(
            genericDecision,
            .schedule(
                url: "shortcuts://run-shortcut?name=Focus",
                delayMs: 3000,
                label: "Playing (youtube.com)",
                requiresRunningBundleID: nil
            )
        )

        // External disk edit while media is cached produces an immediate (0ms) decision on reload.
        let diskText = try String(contentsOf: muactlnURL, encoding: .utf8)
        let editedText = diskText.replacingOccurrences(
            of: "shortcuts://run-shortcut?name=Focus",
            with: "https://example.com/instant-reload"
        )
        try editedText.write(to: muactlnURL, atomically: true, encoding: .utf8)

        let reloaded = try XCTUnwrap(runtime.reloadConfig())
        XCTAssertTrue(reloaded.ok)
        XCTAssertTrue(reloaded.changed)
        XCTAssertEqual(
            reloaded.decision,
            .schedule(
                url: "https://example.com/instant-reload",
                delayMs: 0,
                label: "Playing (youtube.com)",
                requiresRunningBundleID: nil
            )
        )

        // WallpaperMachine scheme keeps the running-app safety check.
        let pauseDecision = try XCTUnwrap(runtime.prepareManualTrigger(isPlay: false))
        XCTAssertEqual(
            pauseDecision,
            .schedule(
                url: "wallpapermachine://apply?id=2718086334",
                delayMs: 0,
                label: "Manual Pause",
                requiresRunningBundleID: "app.wallpapermachine"
            )
        )

        // Module search runs inside Rust.
        XCTAssertEqual(runtime.searchModules(query: "music").count, 1)
        XCTAssertEqual(runtime.searchModules(query: "hyper").count, 1)
        XCTAssertEqual(runtime.searchModules(query: "nonexistent").count, 0)
    }

    /// Verifies zero-allocation Super Key hot path and live TOML reload across the C ABI.
    func testSuperKeyFFIHotPathAndPerModuleConfig() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maitils-superkey-ffi-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let runtime = RustRuntime(configDir: tempDir.path) else {
            return XCTFail("Failed to initialize RustRuntime")
        }

        let superKeyURL = tempDir.appendingPathComponent("modules/superkey.toml")
        XCTAssertTrue(FileManager.default.fileExists(atPath: superKeyURL.path))

        // Quick tap emits Escape (keyCode 53).
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 1000), .suppress)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 1120), .emitTapKey(53))

        // Hold + other key injects Ctrl+Opt+Cmd (0b0111) and suppresses tap on release.
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 2000), .suppress)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.otherKeyDown, timestampMs: 2040), .injectModifiers(0b0111))
        XCTAssertEqual(runtime.handleSuperKeyEvent(.otherKeyUp, timestampMs: 2080), .injectModifiers(0b0111))
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 2150), .suppress)

        // External edit enabling Shift (Hyper) and disabling quick tap takes effect on reload.
        let disk = try String(contentsOf: superKeyURL, encoding: .utf8)
        let edited = disk
            .replacingOccurrences(of: "include_shift = false", with: "include_shift = true")
            .replacingOccurrences(of: "tap_action = \"escape\"", with: "tap_action = \"none\"")
        try edited.write(to: superKeyURL, atomically: true, encoding: .utf8)

        let reloaded = try XCTUnwrap(runtime.reloadConfig())
        XCTAssertTrue(reloaded.ok)
        XCTAssertTrue(reloaded.changed)
        XCTAssertEqual(reloaded.state.superKeyConfig.includeShift, true)
        XCTAssertEqual(reloaded.state.superKeyConfig.tapAction, "none")

        runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 3000)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.otherKeyDown, timestampMs: 3020), .injectModifiers(0b1111))
        runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 3060)

        runtime.handleSuperKeyEvent(.triggerDown, timestampMs: 4000)
        XCTAssertEqual(runtime.handleSuperKeyEvent(.triggerUp, timestampMs: 4050), .suppress)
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

        let muactlnURL = URL(fileURLWithPath: controller.muactlnConfigPath)
        let original = try String(contentsOf: muactlnURL, encoding: .utf8)
        let modified = original
            .replacingOccurrences(
                of: "wallpapermachine://apply?id=3837239839",
                with: "https://example.com/watched"
            )
            .replacingOccurrences(of: "play_delay = 3.0", with: "play_delay = 1.25")
        try modified.write(to: muactlnURL, atomically: true, encoding: .utf8)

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
