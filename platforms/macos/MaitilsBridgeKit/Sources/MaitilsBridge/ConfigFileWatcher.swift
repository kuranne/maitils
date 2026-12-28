import Dispatch
import Foundation

/// Event-driven, zero-polling watcher for Maitils's per-module XDG TOML configuration files.
/// Watches both parent directories and individual files so atomic rename-based saves remain tracked.
@MainActor
public final class ConfigFileWatcher {
    private let configDir: String
    private let filePaths: [String]
    private let onChange: @MainActor () -> Void

    private nonisolated(unsafe) var sources: [DispatchSourceFileSystemObject] = []
    private var debounceTask: Task<Void, Never>?
    private var isStopped = false

    /// Creates a watcher covering `configDir`, its `modules/` directory, and all supplied `filePaths`.
    public init(
        configDir: String,
        filePaths: [String],
        onChange: @escaping @MainActor () -> Void
    ) {
        self.configDir = configDir
        self.filePaths = filePaths
        self.onChange = onChange
    }

    deinit {
        for source in sources {
            source.cancel()
        }
    }

    /// Starts watching all configured directories and files for changes.
    public func start() {
        isStopped = false
        attachSources()
    }

    /// Stops all filesystem event sources and cancels any pending debounced callback.
    public func stop() {
        isStopped = true
        debounceTask?.cancel()
        debounceTask = nil
        cancelSources()
    }

    /// Cancels existing dispatch sources and attaches fresh watches to every existing target path.
    private func attachSources() {
        cancelSources()
        guard !isStopped else { return }

        let modulesDir = (configDir as NSString).appendingPathComponent("modules")
        var authorDirs: [String] = []
        var scopedConfigFiles: [String] = []
        if let children = try? FileManager.default.contentsOfDirectory(atPath: modulesDir) {
            for child in children where !child.hasPrefix(".") {
                let full = (modulesDir as NSString).appendingPathComponent(child)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                    authorDirs.append(full)
                    if let subChildren = try? FileManager.default.contentsOfDirectory(atPath: full) {
                        for sub in subChildren where sub.hasSuffix(".toml") && !sub.hasPrefix(".") {
                            scopedConfigFiles.append((full as NSString).appendingPathComponent(sub))
                        }
                    }
                }
            }
        }
        let targets = uniquePaths([configDir, modulesDir] + authorDirs + scopedConfigFiles + filePaths)

        for path in targets {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }

            // Deliver events on the main queue to avoid Swift 6 @MainActor closure assertions.
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend, .attrib],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.scheduleNotification()
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            sources.append(source)
        }
    }

    /// Cancels every active dispatch source; cancel handlers close the underlying descriptors.
    private func cancelSources() {
        let active = sources
        sources.removeAll()
        for source in active {
            source.cancel()
        }
    }

    /// Debounces bursts of filesystem events (such as atomic save-and-rename sequences).
    private func scheduleNotification() {
        guard !isStopped else { return }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self, !self.isStopped else { return }
            self.debounceTask = nil
            // Re-attach watches so files replaced via atomic rename remain observed.
            self.attachSources()
            self.onChange()
        }
    }

    /// Removes duplicate path strings while preserving insertion order.
    private func uniquePaths(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.filter { path in
            !path.isEmpty && seen.insert(path).inserted
        }
    }
}
