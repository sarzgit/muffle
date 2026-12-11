import Foundation

/// The headphones accept one control connection. This per-user lock stops the CLI and the app on this
/// Mac from both trying; the loser gets a clear "busy" error instead of a vague open failure.
/// The OS drops the lock if the process exits, so a crash never leaves it stuck.
final class ChannelLock {
    private var descriptor: Int32 = -1

    static var path: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muffle", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("control.lock").path
    }

    /// Returns false when another Muffle process holds it.
    func acquire() -> Bool {
        if descriptor >= 0 { return true }
        let fd = open(Self.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }
        descriptor = fd
        return true
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
