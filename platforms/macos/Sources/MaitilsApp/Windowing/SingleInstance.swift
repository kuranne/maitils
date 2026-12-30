import AppKit
import Darwin
import Foundation

/// Enforces a single running Maitils instance per bundle identifier (Prod and Dev remain isolated).
///
/// When a second instance launches, it signals the existing process to reopen its main window,
/// activates it, and terminates before initializing `RustRuntime`, event taps, or config watchers.
@MainActor
enum SingleInstance {
    private static var lockFD: Int32 = -1

    static var bundleID: String {
        Bundle.main.bundleIdentifier ?? "local.kuranne.Maitils"
    }

    static var reopenNotificationName: Notification.Name {
        Notification.Name("\(bundleID).reopen")
    }

    /// Attempts to claim the exclusive process lock; forwards reopen and exits if another copy owns it.
    static func claimOrForwardAndExit() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        guard lockFD < 0 else { return }

        let lockPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("maitils-\(bundleID).lock")
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            lockFD = fd
            return
        }

        close(fd)
        DistributedNotificationCenter.default().postNotificationName(
            reopenNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )

        let myPID = ProcessInfo.processInfo.processIdentifier
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != myPID }) {
            existing.activate(options: [.activateAllWindows])
        }
        Darwin.exit(0)
    }

    /// Releases the exclusive process lock during clean termination.
    static func release() {
        guard lockFD >= 0 else { return }
        flock(lockFD, LOCK_UN)
        close(lockFD)
        lockFD = -1
    }
}
