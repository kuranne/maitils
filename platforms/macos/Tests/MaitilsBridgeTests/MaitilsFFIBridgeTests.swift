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
        XCTAssertTrue(FileManager.default.fileExists(atPath: generalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: muactlnURL.path))

        let initialState = try XCTUnwrap(runtime.getState())
        XCTAssertEqual(initialState.descriptors.first?.id, "muactln")
        XCTAssertEqual(initialState.muactlnConfig.enabled, true)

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
        XCTAssertEqual(runtime.searchModules(query: "nonexistent").count, 0)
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
