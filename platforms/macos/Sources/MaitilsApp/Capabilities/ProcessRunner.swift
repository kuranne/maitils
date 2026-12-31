import Foundation

/// Captured outcome of executing a subprocess via `ProcessRunner`.
struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
}

/// Thread-safe data accumulator for draining subprocess pipes concurrently without deadlocking.
private final class PipeDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Shared subprocess helper surfacing launch failures, exit codes, and captured output.
///
/// Drains stdout and stderr concurrently before `waitUntilExit()` so outputs larger than
/// macOS's 64 KB POSIX pipe buffer (for example, `brew info --cask --json=v2`) never deadlock.
enum ProcessRunner {
    private static func mergedEnvironment(_ overrides: [String: String]?) -> [String: String]? {
        guard let overrides, !overrides.isEmpty else { return nil }
        var env = ProcessInfo.processInfo.environment
        for (key, value) in overrides {
            env[key] = value
        }
        return env
    }

    private static func readPipesConcurrently(stdout: Pipe, stderr: Pipe) -> (Data, Data) {
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .utility)

        group.enter()
        queue.async {
            outBox.set(stdout.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        queue.async {
            errBox.set(stderr.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        group.wait()
        return (outBox.get(), errBox.get())
    }

    static func run(
        _ executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        if let env = mergedEnvironment(environment) {
            process.environment = env
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        // Drain pipes concurrently BEFORE waitUntilExit() to prevent 64 KB pipe buffer deadlock.
        let (stdoutData, stderrData) = readPipesConcurrently(stdout: stdoutPipe, stderr: stderrPipe)
        process.waitUntilExit()

        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    static func launch(_ executablePath: String, arguments: [String]) -> Result<Void, Error> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        do {
            try process.run()
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    /// Runs a subprocess asynchronously without blocking the main actor and terminates it cleanly on task cancellation.
    static func runAsync(
        _ executablePath: String,
        arguments: [String],
        stdin: String? = nil,
        environment: [String: String]? = nil
    ) async -> ProcessResult {
        final class ProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var process: Process?
            private var cancelled = false

            func attach(_ process: Process) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled {
                    return false
                }
                self.process = process
                return true
            }

            func clear() {
                lock.lock()
                process = nil
                lock.unlock()
            }

            func cancel() {
                let target: Process?
                lock.lock()
                cancelled = true
                target = process
                lock.unlock()
                if let target, target.isRunning {
                    target.terminate()
                }
            }
        }

        let box = ProcessBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executablePath)
                    process.arguments = arguments
                    if let env = mergedEnvironment(environment) {
                        process.environment = env
                    }

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    let stdinPipe: Pipe?
                    if stdin != nil {
                        let pipe = Pipe()
                        process.standardInput = pipe
                        stdinPipe = pipe
                    } else {
                        stdinPipe = nil
                    }

                    guard box.attach(process) else {
                        continuation.resume(returning: ProcessResult(exitCode: -15, stdout: "", stderr: "Cancelled"))
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        box.clear()
                        continuation.resume(returning: ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription))
                        return
                    }

                    if let stdin, let stdinPipe {
                        if let data = stdin.data(using: .utf8) {
                            stdinPipe.fileHandleForWriting.write(data)
                        }
                        try? stdinPipe.fileHandleForWriting.close()
                    }

                    // Drain pipes concurrently BEFORE waitUntilExit() to prevent 64 KB pipe buffer deadlock.
                    let (stdoutData, stderrData) = readPipesConcurrently(stdout: stdoutPipe, stderr: stderrPipe)
                    process.waitUntilExit()
                    box.clear()

                    continuation.resume(returning: ProcessResult(
                        exitCode: process.terminationStatus,
                        stdout: String(decoding: stdoutData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                        stderr: String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
