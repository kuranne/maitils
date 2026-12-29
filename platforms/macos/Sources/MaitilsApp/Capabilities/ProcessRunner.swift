import Foundation

/// Captured outcome of executing a subprocess via `ProcessRunner`.
struct ProcessResult: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
}

/// Shared subprocess helper surfacing launch failures, exit codes, and captured output.
enum ProcessRunner {
    static func run(_ executablePath: String, arguments: [String]) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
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
        stdin: String? = nil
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

                    process.waitUntilExit()
                    box.clear()

                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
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
