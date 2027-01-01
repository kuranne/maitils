import AppKit
import Foundation

/// Safe two-stage executor for Uninstall, App Reset, and Orphan Cleanup.
///
/// Validates every path through Rust guardrails immediately before touching disk, batches root-owned
/// items into ONE single native macOS Admin prompt using an argv-passed `0600` manifest file (zero
/// shell interpolation injection), and flushes `cfprefsd` after removing `.plist` preferences.
enum AppUninstallerExecutor {
    struct ExecutionRequest: Sendable {
        let mode: UninstallerOperationMode
        let app: InstalledAppDTO?
        let useHomebrewUninstall: Bool
        let brewPath: String?
        let selectedItems: [ResidualItemDTO]
        let deleteMode: UninstallerDeleteMode
        let quitRunningAndUnloadAgents: Bool
        let flushCfprefsd: Bool
        let protectedApps: [String]
    }

    struct ExecutionResult: Sendable {
        let outcomes: [ExecutionItemOutcomeDTO]
        let caskResult: String?
        let report: ReportOutputDTO
    }

    /// Checks whether a path (including a broken symlink) still exists on disk without following links.
    static func itemExistsOnDisk(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    /// Executes the requested removal workflow and streams human-readable progress messages.
    static func execute(
        request: ExecutionRequest,
        callRust: AppUninstallerScanner.RustEnvelopeCaller,
        onSuppressAppName: @Sendable (String) -> Void,
        onUnsuppressAppName: @Sendable (String) -> Void,
        onProgress: @Sendable (String) -> Void
    ) async -> ExecutionResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        var outcomes: [ExecutionItemOutcomeDTO] = []
        var caskResult: String?

        // Suppress Trash Watcher for this app bundle while Maitils executes uninstall.
        let appBundleName = request.app.map { URL(fileURLWithPath: $0.path).lastPathComponent }
        if let appBundleName, request.mode == .uninstall {
            onSuppressAppName(appBundleName)
        }
        defer {
            if let appBundleName, request.mode == .uninstall {
                onUnsuppressAppName(appBundleName)
            }
        }

        // 0. Re-validate all candidate paths through Rust guardrails.
        onProgress(L10n.tr("Validating selected paths against safety guardrails…"))
        let validatedMap = await validateTargets(
            request.selectedItems.map { DeletionTargetRequestDTO(path: $0.path, rmdirOnly: $0.rmdirOnly) },
            homeDir: home,
            protectedApps: request.protectedApps,
            callRust: callRust
        )

        var allowedItems: [ResidualItemDTO] = []
        for item in request.selectedItems {
            if let v = validatedMap[item.path], v.allowed {
                var copy = item
                copy.requiresAdmin = item.requiresAdmin || v.requiresAdmin
                allowedItems.append(copy)
            } else {
                let reason = validatedMap[item.path]?.reason ?? L10n.tr("Blocked by safety guardrails")
                outcomes.append(ExecutionItemOutcomeDTO(path: item.path, status: .skipped, sizeBytes: item.sizeBytes, note: reason))
            }
        }

        // 1. Pre-flight: quit running app & unload user LaunchAgents.
        if request.quitRunningAndUnloadAgents, let app = request.app, request.mode != .orphanCleanup {
            if !app.bundleID.isEmpty {
                onProgress(String(format: L10n.tr("Quitting %@…"), app.name))
                await terminateRunningApp(bundleID: app.bundleID)
            }
            for item in allowedItems where item.path.hasPrefix("\(home)/Library/LaunchAgents/") && item.path.hasSuffix(".plist") {
                let uid = getuid()
                _ = await ProcessRunner.runAsync("/bin/launchctl", arguments: ["bootout", "gui/\(uid)", item.path])
            }
        }

        // 2. Stage 1: Homebrew Cask uninstall (without --zap) in Uninstall mode.
        var handledByBrew = false
        if request.mode == .uninstall,
           request.useHomebrewUninstall,
           let cask = request.app?.cask,
           let brewPath = request.brewPath {
            handledByBrew = true
            onProgress(String(format: L10n.tr("Running brew uninstall --cask %@…"), cask.token))
            let brewRes = await ProcessRunner.runAsync(
                brewPath,
                arguments: ["uninstall", "--cask", cask.token],
                environment: AppUninstallerScanner.brewEnvironment
            )
            if brewRes.succeeded {
                caskResult = "Uninstalled via Homebrew (no --zap)"
            } else {
                let snippet = brewRes.stderr.isEmpty ? "exit \(brewRes.exitCode)" : brewRes.stderr
                caskResult = "Failed: \(snippet)"
                if let app = request.app {
                    outcomes.append(ExecutionItemOutcomeDTO(path: app.path, status: .failed, sizeBytes: app.sizeBytes ?? 0, note: snippet))
                }
            }
        }

        // 3. Stage 2: Split residuals into user-deletable vs root-owned batch.
        var userItems: [ResidualItemDTO] = []
        var rootItems: [ResidualItemDTO] = []
        var removedAnyPlist = false

        for item in allowedItems {
            if handledByBrew && item.category == .appBundle {
                // Skip explicit app bundle delete because Homebrew Stage 1 already uninstalled it.
                if let app = request.app, !Self.itemExistsOnDisk(app.path) {
                    outcomes.append(ExecutionItemOutcomeDTO(path: item.path, status: .removed, sizeBytes: item.sizeBytes, note: "Removed by Homebrew"))
                }
                continue
            }
            if !Self.itemExistsOnDisk(item.path) {
                if handledByBrew {
                    outcomes.append(ExecutionItemOutcomeDTO(path: item.path, status: .removed, sizeBytes: item.sizeBytes, note: "Removed by Homebrew"))
                } else {
                    outcomes.append(ExecutionItemOutcomeDTO(path: item.path, status: .skipped, sizeBytes: item.sizeBytes, note: "Already removed"))
                }
                continue
            }
            if item.requiresAdmin || !fm.isDeletableFile(atPath: item.path) {
                rootItems.append(item)
            } else {
                userItems.append(item)
            }
        }

        for item in userItems {
            onProgress(String(format: L10n.tr("Removing %@…"), URL(fileURLWithPath: item.path).lastPathComponent))
            let res = removeUserItem(item, deleteMode: request.deleteMode)
            outcomes.append(res)
            if res.status == .removed && item.path.contains("/Preferences/") && item.path.hasSuffix(".plist") {
                removedAnyPlist = true
            }
        }

        // Single batched native Admin prompt for any root-owned checked items.
        if !rootItems.isEmpty {
            onProgress(String(format: L10n.tr("Requesting administrator permission for %d system item(s)…"), rootItems.count))
            let rootOutcomes = await removeRootItemsWithAdminPrompt(rootItems, deleteMode: request.deleteMode)
            for out in rootOutcomes {
                outcomes.append(out)
                if out.status == .removed && out.path.contains("/Preferences/") && out.path.hasSuffix(".plist") {
                    removedAnyPlist = true
                }
            }
        }

        // 4. Stage 3: Flush cfprefsd cache when preference plist files were deleted.
        if request.flushCfprefsd && removedAnyPlist {
            onProgress(L10n.tr("Flushing cfprefsd preferences cache…"))
            if let bundleID = request.app?.bundleID, !bundleID.isEmpty {
                _ = await ProcessRunner.runAsync("/usr/bin/defaults", arguments: ["delete", bundleID])
            }
            _ = await ProcessRunner.runAsync("/usr/bin/killall", arguments: ["cfprefsd"])
        }

        // 5. Generate Markdown + JSON report in Rust.
        let modeLabel: String = {
            switch request.mode {
            case .uninstall: return "Uninstall"
            case .resetData: return "Reset App Data"
            case .orphanCleanup: return "Orphan Cleanup"
            }
        }()

        let report = await generateReport(
            mode: modeLabel,
            appName: request.app?.name ?? "",
            bundleID: request.app?.bundleID ?? "",
            caskToken: request.useHomebrewUninstall ? request.app?.cask?.token : nil,
            caskResult: caskResult,
            outcomes: outcomes,
            callRust: callRust
        )

        return ExecutionResult(outcomes: outcomes, caskResult: caskResult, report: report)
    }

    // MARK: - Helpers

    private static func validateTargets(
        _ targets: [DeletionTargetRequestDTO],
        homeDir: String,
        protectedApps: [String],
        callRust: AppUninstallerScanner.RustEnvelopeCaller
    ) async -> [String: ValidatedTargetDTO] {
        struct Payload: Encodable {
            let home_dir: String
            let protected_apps: [String]
            let targets: [DeletionTargetRequestDTO]
        }
        struct Response: Decodable {
            let ok: Bool
            let results: [ValidatedTargetDTO]
        }
        guard let data = try? JSONEncoder().encode(
            Payload(home_dir: homeDir, protected_apps: protectedApps, targets: targets)
        ),
              let json = String(data: data, encoding: .utf8),
              let respData = await callRust("kuranne.uninstaller.validate_targets/1", json),
              let decoded = try? JSONDecoder().decode(Response.self, from: respData) else {
            return [:]
        }
        var map: [String: ValidatedTargetDTO] = [:]
        for r in decoded.results { map[r.path] = r }
        return map
    }

    private static func terminateRunningApp(bundleID: String) async {
        let running = await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        }
        guard !running.isEmpty else { return }
        await MainActor.run {
            for app in running { app.terminate() }
        }
        for _ in 0..<10 {
            let stillAlive = await MainActor.run {
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { !$0.isTerminated }
            }
            if !stillAlive { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
        await MainActor.run {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) where !app.isTerminated {
                app.forceTerminate()
            }
        }
    }

    private static func removeUserItem(_ item: ResidualItemDTO, deleteMode: UninstallerDeleteMode) -> ExecutionItemOutcomeDTO {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: item.path)
        do {
            if item.rmdirOnly {
                let contents = try fm.contentsOfDirectory(atPath: item.path)
                guard contents.isEmpty else {
                    return ExecutionItemOutcomeDTO(path: item.path, status: .skipped, sizeBytes: item.sizeBytes, note: "Directory not empty (rmdir only)")
                }
            }
            switch deleteMode {
            case .trash:
                try fm.trashItem(at: url, resultingItemURL: nil)
            case .permanent:
                try fm.removeItem(at: url)
            }
            return ExecutionItemOutcomeDTO(path: item.path, status: .removed, sizeBytes: item.sizeBytes, note: nil)
        } catch {
            return ExecutionItemOutcomeDTO(path: item.path, status: .failed, sizeBytes: item.sizeBytes, note: error.localizedDescription)
        }
    }

    /// Removes root-owned files via a single `osascript` admin prompt using an immutable inline
    /// `/bin/sh` script and a base64-encoded manifest passed via `argv` (zero writable temp files).
    private static func removeRootItemsWithAdminPrompt(
        _ items: [ResidualItemDTO],
        deleteMode: UninstallerDeleteMode
    ) async -> [ExecutionItemOutcomeDTO] {
        let fm = FileManager.default
        let homeDir = fm.homeDirectoryForCurrentUser.path
        let trashDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").path

        // Reject paths containing control characters or non-absolute prefixes instead of mutating them.
        var validItems: [ResidualItemDTO] = []
        var preFailed: [ExecutionItemOutcomeDTO] = []
        for item in items {
            let p = item.path
            if p.isEmpty
                || !p.hasPrefix("/")
                || p.contains("\n")
                || p.contains("\r")
                || p.contains("\t")
                || p.contains("\0")
                || p.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
                preFailed.append(
                    ExecutionItemOutcomeDTO(
                        path: p,
                        status: .failed,
                        sizeBytes: item.sizeBytes,
                        note: L10n.tr("Blocked invalid target path")
                    )
                )
            } else {
                validItems.append(item)
            }
        }
        if validItems.isEmpty {
            return preFailed
        }

        // Manifest format: "<mode>\t<path>" where mode is "trash", "rm", or "rmdir".
        let manifestLines = validItems.map { item -> String in
            let safeMode = item.rmdirOnly ? "rmdir" : (deleteMode == .permanent ? "rm" : "trash")
            return "\(safeMode)\t\(item.path)"
        }
        guard let manifestData = manifestLines.joined(separator: "\n").appending("\n").data(using: .utf8) else {
            return preFailed + validItems.map {
                ExecutionItemOutcomeDTO(path: $0.path, status: .failed, sizeBytes: $0.sizeBytes, note: "Invalid UTF-8 path")
            }
        }
        let manifestB64 = manifestData.base64EncodedString()

        // Re-validate every target in root context right before acting to prevent symlink TOCTOU.
        let inlineScript = """
        set -u
        MANIFEST_B64="$1"
        TRASH_DIR="$2"
        HOME_DIR="$3"
        # Fail closed and loudly when the validator runtime is unusable (e.g. missing CLT python3 shim).
        /usr/bin/python3 -c 'pass' >/dev/null 2>&1 || { echo MAITILS_VALIDATOR_UNAVAILABLE >&2; exit 3; }
        VALIDATOR_BODY="$(cat <<'PY'
        import os, sys
        target, home = sys.argv[1], sys.argv[2]
        if not target.startswith("/") or any(c in target for c in "\\n\\r\\t\\0"):
            sys.exit(1)
        parts = [p for p in target.split("/") if p]
        if ".." in parts:
            sys.exit(1)
        norm = "/" + "/".join(parts)
        canon_home = os.path.realpath(home)
        existing = norm
        tail = []
        while not os.path.lexists(existing):
            parent, name = os.path.split(existing)
            if parent == existing:
                break
            tail.append(name)
            existing = parent
        canon = os.path.realpath(existing)
        for seg in reversed(tail):
            canon = os.path.join(canon, seg)
        cur = os.path.dirname(norm)
        while cur and cur != "/" and cur != home and cur != canon_home:
            if os.path.islink(cur):
                link_canon = os.path.realpath(cur)
                if not any(link_canon.startswith(p) for p in (
                    "/Applications/", "/Library/", "/private/var/db/receipts/",
                    canon_home + "/Library/", canon_home + "/Applications/", canon_home + "/."
                )):
                    sys.exit(1)
            nxt = os.path.dirname(cur)
            if nxt == cur:
                break
            cur = nxt
        for check in (norm, canon):
            low = check.lower().rstrip("/")
            if low in ("/", "/system", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/private/var/vm", "/applications/safari.app") or any(
                low.startswith(p) for p in ("/system/", "/usr/", "/bin/", "/sbin/", "/etc/", "/private/etc/", "/private/var/vm/", "/applications/utilities/")
            ):
                sys.exit(1)
            leaf = low.rsplit("/", 1)[-1]
            if leaf in ("maitils.app", "maitils dev.app") or "/.config/maitils" in low or "/.local/share/maitils" in low or "local.kuranne.maitils" in low:
                sys.exit(1)
            # Protect sensitive home dotfiles matching guardrails.rs.
            home_norm = home.rstrip("/").lower()
            canon_norm = canon_home.rstrip("/").lower()
            protected_dots = (".ssh", ".gnupg", ".config", ".local", ".zshrc", ".zprofile", ".bashrc", ".bash_profile", ".gitconfig", ".trash", ".netrc", ".aws", ".kube")
            for hb in (home_norm, canon_norm):
                if low.startswith(hb + "/."):
                    rel = low[len(hb) + 1:].split("/", 1)[0]
                    if rel in protected_dots:
                        sys.exit(1)
            allowed = (
                check.startswith("/Applications/")
                or check.startswith("/Library/")
                or (check.startswith("/private/var/db/receipts/") and (check.endswith(".bom") or check.endswith(".plist")))
                or check.startswith(home.rstrip("/") + "/Library/")
                or check.startswith(canon_home.rstrip("/") + "/Library/")
                or check.startswith(home.rstrip("/") + "/Applications/")
                or check.startswith(canon_home.rstrip("/") + "/Applications/")
                or check.startswith(home.rstrip("/") + "/.")
                or check.startswith(canon_home.rstrip("/") + "/.")
            )
            if not allowed:
                sys.exit(1)
        sys.exit(0)
        PY
        )"
        # Single interpreter run validates the whole manifest and emits only accepted lines.
        VALIDATOR_DRIVER='import sys
        body, home = sys.argv[1], sys.argv[2]
        for raw in sys.stdin.read().split("\\n"):
            if "\\t" not in raw:
                continue
            target = raw.split("\\t", 1)[1]
            sys.argv = ["validator", target, home]
            try:
                exec(body, {"__name__": "validator"})
            except SystemExit as e:
                if e.code == 0:
                    print(raw)
            except Exception:
                pass
        '
        FILTERED="$(printf '%s' "$MANIFEST_B64" | /usr/bin/base64 -D | /usr/bin/python3 -c "$VALIDATOR_DRIVER" "$VALIDATOR_BODY" "$HOME_DIR")" || { echo MAITILS_VALIDATOR_UNAVAILABLE >&2; exit 3; }
        printf '%s\\n' "$FILTERED" | while IFS="$(printf '\\t')" read -r mode target; do
            [ -n "$target" ] || continue
            case "$target" in
                /Library/LaunchDaemons/*.plist)
                    /bin/launchctl bootout system "$target" >/dev/null 2>&1 || true
                    ;;
                /private/var/db/receipts/*.plist)
                    pkg="$(basename "$target" .plist)"
                    case "$pkg" in
                        ""|-*|*/*) ;;
                        *) /usr/sbin/pkgutil --forget "$pkg" >/dev/null 2>&1 || true ;;
                    esac
                    ;;
            esac
            if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                continue
            fi
            if [ "$mode" = "rmdir" ]; then
                rmdir -- "$target" >/dev/null 2>&1 || true
            elif [ "$mode" = "trash" ] && [ -d "$TRASH_DIR" ] && [ ! -L "$TRASH_DIR" ]; then
                base="$(basename -- "$target")"
                dest="$TRASH_DIR/$base"
                if [ -e "$dest" ] || [ -L "$dest" ]; then
                    dest="$TRASH_DIR/${base}.$$.$(date +%s)"
                fi
                mv -- "$target" "$dest" >/dev/null 2>&1 || rm -rf -- "$target"
            else
                rm -rf -- "$target"
            fi
        done
        exit 0
        """

        let appleScript = """
        on run argv
            set inlineScript to item 1 of argv
            set manifestB64 to item 2 of argv
            set trashPath to item 3 of argv
            set homePath to item 4 of argv
            do shell script "/bin/sh -c " & quoted form of inlineScript & " -- " & quoted form of manifestB64 & " " & quoted form of trashPath & " " & quoted form of homePath with administrator privileges
        end run
        """

        let res = await ProcessRunner.runAsync(
            "/usr/bin/osascript",
            arguments: ["-e", appleScript, inlineScript, manifestB64, trashDir, homeDir]
        )

        if !res.succeeded && res.stderr.contains("MAITILS_VALIDATOR_UNAVAILABLE") {
            let note = L10n.tr("Target validator unavailable (python3 missing); nothing was removed")
            return preFailed + validItems.map {
                ExecutionItemOutcomeDTO(path: $0.path, status: .failed, sizeBytes: $0.sizeBytes, note: note)
            }
        }

        let cancelled = !res.succeeded && (res.stderr.contains("-128") || res.stderr.lowercased().contains("cancel"))
        if cancelled {
            let note = L10n.tr("Administrator authorization cancelled")
            return preFailed + validItems.map {
                ExecutionItemOutcomeDTO(path: $0.path, status: .skipped, sizeBytes: $0.sizeBytes, note: note)
            }
        }

        return preFailed + validItems.map { item in
            let gone = !Self.itemExistsOnDisk(item.path)
            if gone {
                return ExecutionItemOutcomeDTO(
                    path: item.path,
                    status: .removed,
                    sizeBytes: item.sizeBytes,
                    note: "Removed with administrator approval"
                )
            }
            if !res.succeeded {
                return ExecutionItemOutcomeDTO(
                    path: item.path,
                    status: .failed,
                    sizeBytes: item.sizeBytes,
                    note: res.stderr.isEmpty ? "Administrator command failed (exit \(res.exitCode))" : res.stderr
                )
            }
            return ExecutionItemOutcomeDTO(
                path: item.path,
                status: .skipped,
                sizeBytes: item.sizeBytes,
                note: item.rmdirOnly ? "Directory not empty" : "Item remained on disk"
            )
        }
    }

    private static func generateReport(
        mode: String,
        appName: String,
        bundleID: String,
        caskToken: String?,
        caskResult: String?,
        outcomes: [ExecutionItemOutcomeDTO],
        callRust: AppUninstallerScanner.RustEnvelopeCaller
    ) async -> ReportOutputDTO {
        let iso = ISO8601DateFormatter().string(from: Date())
        struct Payload: Encodable {
            let mode: String
            let timestamp: String
            let app_name: String
            let bundle_id: String
            let cask_token: String?
            let cask_result: String?
            let items: [ExecutionItemOutcomeDTO]
        }
        struct Response: Decodable {
            let ok: Bool
            let report: ReportOutputDTO
        }
        if let data = try? JSONEncoder().encode(
            Payload(
                mode: mode,
                timestamp: iso,
                app_name: appName,
                bundle_id: bundleID,
                cask_token: caskToken,
                cask_result: caskResult,
                items: outcomes
            )
        ),
           let json = String(data: data, encoding: .utf8),
           let respData = await callRust("kuranne.uninstaller.format_report/1", json),
           let decoded = try? JSONDecoder().decode(Response.self, from: respData) {
            return decoded.report
        }

        let removed = outcomes.filter { $0.status == .removed }
        let reclaimed = removed.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
        return ReportOutputDTO(
            markdown: "# Maitils App Uninstaller Report\n\n- **Mode**: \(mode)\n- **Removed**: \(removed.count)\n",
            json: "{}",
            totalReclaimedBytes: reclaimed,
            formattedReclaimed: formatUninstallerBytes(reclaimed),
            removedCount: removed.count,
            skippedCount: outcomes.filter { $0.status == .skipped }.count,
            failedCount: outcomes.filter { $0.status == .failed }.count
        )
    }
}
