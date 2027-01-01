import AppKit
import Darwin
import Foundation

/// Resolve interrupted Quick Listen sessions from either data store before connecting.
@MainActor
enum Startup {
    static let warning = "QuickListenInterrupted.v1"
    static let folder = "Muffle Crema"
    static let bundleID = "dev.sarzgit.muffle"
    private static var instance: FileHandle?

    private static func trustedDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == geteuid() && info.st_mode & 0o7022 == 0
    }

    static func acquire(in directory: URL) -> FileHandle? {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        guard trustedDirectory(dir) else { return nil }
        let fd = openat(dir, "dev.sarzgit.muffle.instance", O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // A missing defaults domain can also mean an unreadable plist. Never
    // interpret an inaccessible or malformed recovery marker as a clean exit.
    static func savedWarning(in directory: URL, domain: String) throws -> Bool {
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(dir) }
        guard trustedDirectory(dir) else { throw CocoaError(.fileReadNoPermission) }
        let fd = openat(dir, domain + ".plist", O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { return false }
            throw CocoaError(.fileReadNoPermission)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 16 * 1024 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o7022 == 0, info.st_size > 0, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size,
              let settings = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        guard let value = settings[warning] else { return false }
        guard let flag = value as? Bool else { throw CocoaError(.fileReadCorruptFile) }
        return flag
    }

    static func recover(defaults: UserDefaults, domain: String, file: URL,
                        preferences: URL? = nil, confirm: () -> Bool) -> Bool {
        let marker = Interruption(file: file)
        func classicPending() -> Bool {
            guard let value = defaults.persistentDomain(forName: domain)?[warning] else { return false }
            return (value as? Bool) != false
        }
        func onDisk() -> Bool? {
            guard let preferences else { return false }
            return try? savedWarning(in: preferences, domain: domain)
        }
        let saved = onDisk()
        let classicPendingFlag = classicPending()
        let crema = marker.pending
        let swiftClean = (saved == false) && !classicPendingFlag && !crema
        let policy = BloodScenesBridge.planStartupRecovery(
            prefsReadable: saved != nil,
            prefsFlag: saved == true,
            defaultsPending: classicPendingFlag,
            filePending: crema
        )
        switch policy {
        case .failClosed: return false
        case .clean:
            // Independent Swift safety backstop: never let a defective `.clean` Blood decision
            // bypass unreadable preferences or any pending recovery marker (A-S3-15).
            guard swiftClean else { return false }
            return true
        case .confirmRecovery: break
        }
        guard let saved else { return false }
        let classic = saved || classicPendingFlag
        guard classic || crema else { return true }
        guard confirm() else { return false }
        if crema {
            do { try marker.clear() } catch { return false }
        }
        if classic {
            defaults.removeObject(forKey: warning)
            guard defaults.synchronize(), !classicPending() else { return false }
        }
        // cfprefsd owns the domain and can coalesce disk writes for several
        // seconds. Only tolerate a still-readable flag we just acknowledged.
        // Never let stale bytes alone bypass confirmation on a later launch.
        guard let current = onDisk() else { return false }
        return !classicPending() && (!current || saved) && !marker.pending
    }

    static func begin() -> Bool {
        // Explicitly initialize NSApplication.shared before live recovery can present modal alerts (A-S5-37).
        let app = NSApplication.shared
        return begin(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            hasOtherRunningInstance: {
                let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                    .first { $0.processIdentifier != getpid() && !$0.isTerminated }
                if let other {
                    other.activate()
                    return true
                }
                return false
            },
            supportDirectory: URL.applicationSupportDirectory,
            preferencesDirectory: URL.libraryDirectory.appending(path: "Preferences", directoryHint: .isDirectory),
            defaults: .standard,
            recoveryDomain: bundleID,
            presentConfirmAlert: {
                let alert = NSAlert()
                alert.messageText = "Quick Listen was interrupted"
                alert.informativeText = "Check your headphones’ noise control before Muffle reconnects."
                alert.addButton(withTitle: "Quit")
                alert.addButton(withTitle: "I’ve checked")
                app.activate(ignoringOtherApps: true)
                return alert.runModal() == .alertSecondButtonReturn
            },
            presentErrorAlert: {
                let alert = NSAlert()
                alert.messageText = "Muffle couldn’t clear the recovery reminder."
                alert.informativeText = "Check for another running copy and verify access to Preferences and Application Support."
                alert.addButton(withTitle: "Quit")
                app.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        )
    }

    package static func begin(
        bundleIdentifier: String?,
        hasOtherRunningInstance: () -> Bool = { false },
        supportDirectory: URL,
        preferencesDirectory: URL,
        defaults: UserDefaults,
        recoveryDomain: String = Startup.bundleID,
        retainLock: Bool = true,
        presentConfirmAlert: () -> Bool,
        presentErrorAlert: () -> Void
    ) -> Bool {
        _ = NSApplication.shared
        guard bundleIdentifier == bundleID else { return false }
        if hasOtherRunningInstance() { return false }
        guard let lock = acquire(in: supportDirectory) else { return false }
        if retainLock {
            instance = lock
        }
        let file = supportDirectory.appending(path: folder, directoryHint: .isDirectory).appending(path: "QuickListen.v1")
        var cancelled = false
        let ready = recover(defaults: defaults, domain: recoveryDomain, file: file, preferences: preferencesDirectory) {
            let confirmed = presentConfirmAlert()
            cancelled = !confirmed
            return confirmed
        }
        if !ready && !cancelled {
            presentErrorAlert()
        }
        return ready
    }
}
