import Darwin
import Foundation

/// Event-driven, strictly opt-in watcher monitoring `~/.Trash` for newly deleted `.app` bundles.
///
/// Uses a `DispatchSourceFileSystemObject` (`O_EVTONLY`) with zero polling. Calling `stop()`
/// immediately cancels the source and closes the file descriptor (zero idle overhead).
final class AppUninstallerTrashWatcher {
    private var fileDescriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var debounceWork: DispatchWorkItem?
    private var knownApps: Set<String> = []
    private var suppressedApps: Set<String> = []
    private let trashPath: String
    private(set) var needsFullDiskAccess = false

    var onAppTrashed: ((URL) -> Void)?

    init() {
        self.trashPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash").path
    }

    deinit {
        stop()
    }

    func suppress(appBundleName: String) {
        suppressedApps.insert(appBundleName.lowercased())
    }

    func unsuppress(appBundleName: String) {
        suppressedApps.remove(appBundleName.lowercased())
        // Re-baseline so our own trashed `.app` does not trigger a prompt right after unsuppressing.
        knownApps = readCurrentTrashedApps() ?? knownApps
    }

    func start() {
        stop()
        needsFullDiskAccess = false

        let fd = open(trashPath, O_EVTONLY)
        guard fd >= 0 else {
            let err = errno
            if err == EPERM || err == EACCES {
                needsFullDiskAccess = true
            }
            return
        }

        if let initial = readCurrentTrashedApps() {
            knownApps = initial
        } else {
            needsFullDiskAccess = true
            close(fd)
            return
        }

        fileDescriptor = fd
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend],
            queue: .main
        )
        src.setEventHandler { [weak self] in
            self?.scheduleDiffCheck()
        }
        src.setCancelHandler { [fd] in
            close(fd)
        }
        source = src
        src.resume()
    }

    func stop() {
        debounceWork?.cancel()
        debounceWork = nil
        if let source {
            self.source = nil
            fileDescriptor = -1
            source.cancel()
        } else if fileDescriptor >= 0 {
            close(fileDescriptor)
            fileDescriptor = -1
        }
    }

    private func scheduleDiffCheck() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.checkForNewApps()
        }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func checkForNewApps() {
        guard let current = readCurrentTrashedApps() else {
            needsFullDiskAccess = true
            return
        }
        let added = current.subtracting(knownApps)
        knownApps = current

        for name in added.sorted() where name.lowercased().hasSuffix(".app") {
            if suppressedApps.contains(name.lowercased()) {
                continue
            }
            let url = URL(fileURLWithPath: (trashPath as NSString).appendingPathComponent(name))
            onAppTrashed?(url)
            break
        }
    }

    private func readCurrentTrashedApps() -> Set<String>? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: trashPath) else {
            return nil
        }
        return Set(entries.filter { $0.lowercased().hasSuffix(".app") })
    }
}
