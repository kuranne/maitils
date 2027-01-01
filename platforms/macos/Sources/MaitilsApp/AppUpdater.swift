import AppKit
import CryptoKit
import Foundation
import MaitilsBridge
import Observation

/// On-demand, SHA-256 verified self-updater querying GitHub Releases (zero background timers).
@Observable
@MainActor
final class AppUpdater {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(Date)
        case available(AppUpdateRelease)
        case downloading(AppUpdateRelease)
        case installing(AppUpdateRelease)
        case failed(String)
    }

    var state: State = .idle

    var isBusy: Bool {
        switch state {
        case .checking, .downloading, .installing:
            return true
        default:
            return false
        }
    }

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.11.0"
    }

    var isDevChannel: Bool {
        Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true
    }

    /// Only allow in-place bundle replacement for production `.app` bundles in writable directories.
    var canSelfInstall: Bool {
        guard !isDevChannel else { return false }
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return false }
        let path = bundleURL.path
        if path.contains("/.build/") || path.contains("/DerivedData/") {
            return false
        }
        let parent = bundleURL.deletingLastPathComponent().path
        return FileManager.default.isWritableFile(atPath: parent)
    }

    /// Queries the latest GitHub Release on demand.
    func checkForUpdates() async {
        guard !isBusy else { return }
        state = .checking

        var request = URLRequest(url: AppUpdateChecker.defaultLatestReleaseAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Maitils/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                state = .failed("GitHub returned HTTP \(http.statusCode).")
                return
            }
            guard let release = AppUpdateChecker.parseGitHubReleaseJSON(data, arch: currentArch()) else {
                state = .failed("Could not parse latest release metadata.")
                return
            }
            if AppUpdateChecker.isNewerVersion(release.version, than: currentVersion) {
                state = .available(release)
            } else {
                state = .upToDate(Date())
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Downloads, verifies SHA-256 against `SHA256SUMS.txt`, extracts, validates signature, swaps
    /// the `.app` bundle via a detached helper process, and relaunches Maitils.
    func downloadAndInstall(
        _ release: AppUpdateRelease,
        onBeforeTerminate: @escaping @MainActor () -> Void
    ) async {
        guard !isBusy else { return }
        guard canSelfInstall else {
            openDMGOrRelease(release)
            return
        }
        guard AppUpdateChecker.isAllowedDownloadURL(release.archiveDownloadURL),
              let checksumsURL = release.checksumsURL,
              AppUpdateChecker.isAllowedDownloadURL(checksumsURL) else {
            state = .failed("Update refused: missing or disallowed checksum/archive URL.")
            return
        }

        state = .downloading(release)
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("maitils-update-\(UUID().uuidString)", isDirectory: true)
        var handoffStarted = false
        defer {
            if !handoffStarted {
                try? fm.removeItem(at: stagingDir)
            }
        }

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            // 1. Fetch and parse expected SHA-256 from SHA256SUMS.txt.
            let (sumsData, sumsResp) = try await URLSession.shared.data(from: checksumsURL)
            if let http = sumsResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                state = .failed("Failed to download SHA256SUMS.txt (HTTP \(http.statusCode)).")
                return
            }
            guard let sumsText = String(data: sumsData, encoding: .utf8),
                  let expectedHash = AppUpdateChecker.parseChecksum(
                      forFilename: release.archiveAssetName,
                      from: sumsText
                  ) else {
                state = .failed("SHA-256 checksum for \(release.archiveAssetName) not found.")
                return
            }

            // 2. Download archive and verify streaming SHA-256.
            let (downloadedURL, archiveResp) = try await URLSession.shared.download(from: release.archiveDownloadURL)
            if let http = archiveResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                state = .failed("Failed to download update archive (HTTP \(http.statusCode)).")
                return
            }
            let archiveURL = stagingDir.appendingPathComponent(release.archiveAssetName)
            try fm.moveItem(at: downloadedURL, to: archiveURL)

            let actualHash = try computeSHA256Hex(fileURL: archiveURL)
            guard actualHash == expectedHash else {
                state = .failed("SHA-256 verification failed. Update aborted.")
                return
            }

            // 3. Pre-validate tar listing, extract with --no-same-owner, audit extracted tree on disk,
            //    verify bundle ID + signature, and clear quarantine only AFTER verification succeeds (MAC-01).
            state = .installing(release)
            let listing = try runProcessCapturingOutput("/usr/bin/tar", arguments: ["-tvzf", archiveURL.path])
            guard MaitilsSecurityValidators.validateTarListing(listing) else {
                state = .failed("Update archive rejected: unsafe entries, symlinks, or too many files.")
                return
            }

            let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

            try runProcess("/usr/bin/tar", arguments: ["--no-same-owner", "-xzf", archiveURL.path, "-C", extractDir.path])
            guard MaitilsSecurityValidators.validateExtractedAppTree(at: extractDir) else {
                state = .failed("Extracted update rejected: unexpected symlink, hardlink, special file, or path escape.")
                return
            }

            let stagedApp = extractDir.appendingPathComponent("Maitils.app")
            let stagedBinary = stagedApp.appendingPathComponent("Contents/MacOS/Maitils")
            guard fm.fileExists(atPath: stagedBinary.path) else {
                state = .failed("Downloaded archive did not contain a valid Maitils.app bundle.")
                return
            }

            if let expectedBundleID = Bundle.main.bundleIdentifier {
                let stagedPlistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
                let stagedBundleID = (NSDictionary(contentsOf: stagedPlistURL)?["CFBundleIdentifier"] as? String)
                guard stagedBundleID == expectedBundleID else {
                    state = .failed("Update rejected: bundle identifier mismatch.")
                    return
                }
            }

            let currentSigInfo = (try? runProcessCapturingOutput(
                "/usr/bin/codesign",
                arguments: ["-dvv", Bundle.main.bundleURL.path]
            )) ?? ""
            var verifyArgs = ["--verify", "--deep", "--strict"]
            if let teamID = MaitilsSecurityValidators.extractTeamIdentifier(fromCodesignOutput: currentSigInfo) {
                NSLog("Maitils AppUpdater: verifying staged update with TeamIdentifier=%@", teamID)
                verifyArgs.append(contentsOf: [
                    "-R",
                    "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\"",
                ])
            } else {
                NSLog("Maitils AppUpdater: running app is ad-hoc signed (no TeamIdentifier); skipping Team ID pinning and relying on HTTPS + SHA256SUMS.txt + bundle ID + codesign --verify --deep --strict")
            }
            verifyArgs.append(stagedApp.path)
            try runProcess("/usr/bin/codesign", arguments: verifyArgs)
            _ = try? runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedApp.path])

            // 4. Spawn detached swap helper with same-volume backup, strict PID-exit wait, and failure alert.
            let targetApp = Bundle.main.bundleURL
            let backupApp = targetApp.deletingLastPathComponent()
                .appendingPathComponent(".Maitils-backup-\(ProcessInfo.processInfo.processIdentifier).app")
            let helperScript = stagingDir.appendingPathComponent("apply-update.sh")
            let scriptBody = """
            #!/bin/sh
            set -eu
            PID="$1"
            STAGED="$2"
            TARGET="$3"
            BACKUP="$4"
            STAGING_DIR="$5"

            alert_failure() {
              /usr/bin/osascript -e "display alert \\"Maitils Update Failed\\" message \\"$1\\" as warning" >/dev/null 2>&1 || true
            }

            i=0
            while [ "$i" -lt 60 ]; do
              if ! kill -0 "$PID" 2>/dev/null; then
                break
              fi
              sleep 0.25
              i=$((i + 1))
            done

            if kill -0 "$PID" 2>/dev/null; then
              rm -rf -- "$STAGING_DIR"
              alert_failure "Maitils did not finish quitting in time. Please quit Maitils manually and try updating again."
              exit 1
            fi

            rm -rf -- "$BACKUP"
            mv -- "$TARGET" "$BACKUP"
            if ! ditto "$STAGED" "$TARGET"; then
              mv -- "$BACKUP" "$TARGET" || true
              rm -rf -- "$STAGING_DIR"
              alert_failure "Failed to replace Maitils.app; the previous version was restored."
              exit 1
            fi
            rm -rf -- "$BACKUP"
            open -n "$TARGET"
            rm -rf -- "$STAGING_DIR"
            """
            try scriptBody.write(to: helperScript, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperScript.path)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                helperScript.path,
                String(ProcessInfo.processInfo.processIdentifier),
                stagedApp.path,
                targetApp.path,
                backupApp.path,
                stagingDir.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            handoffStarted = true

            onBeforeTerminate()
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func openReleasePage(_ release: AppUpdateRelease) {
        NSWorkspace.shared.open(release.htmlURL)
    }

    func openDMGOrRelease(_ release: AppUpdateRelease) {
        NSWorkspace.shared.open(release.dmgDownloadURL ?? release.htmlURL)
    }

    private func currentArch() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "arm64"
        #endif
    }

    private func computeSHA256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class PipeDataBox: @unchecked Sendable {
        var data = Data()
    }

    @discardableResult
    private func runProcess(_ executable: String, arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()

        // Drain stderr concurrently before waiting for exit to prevent 64 KB pipe deadlocks.
        let errBox = PipeDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()

        guard process.terminationStatus == 0 else {
            let errMsg = String(data: errBox.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(
                domain: "MaitilsAppUpdater",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errMsg.isEmpty ? "\(executable) exited with code \(process.terminationStatus)" : errMsg]
            )
        }
        return process.terminationStatus
    }

    private func runProcessCapturingOutput(_ executable: String, arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()

        // Read stdout and stderr concurrently to avoid pipe-buffer deadlocks.
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()

        guard process.terminationStatus == 0 else {
            let errMsg = String(data: errBox.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(
                domain: "MaitilsAppUpdater",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errMsg.isEmpty ? "\(executable) exited with code \(process.terminationStatus)" : errMsg]
            )
        }
        return (String(data: outBox.data, encoding: .utf8) ?? "") + (String(data: errBox.data, encoding: .utf8) ?? "")
    }
}
