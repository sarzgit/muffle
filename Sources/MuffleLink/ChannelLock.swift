import Foundation

/// The headphones accept one control connection. This per-user lock stops the CLI and the app on this
/// Mac from both trying; the loser gets a clear "busy" error instead of a vague open failure.
/// The OS drops the lock if the process exits, so a crash never leaves it stuck.
final class ChannelLock {
    private var descriptor: Int32 = -1

    func acquire(in directory: URL = URL.applicationSupportDirectory.appending(path: "Muffle")) throws {
        guard descriptor < 0 else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw HeadsetError.lockUnavailable
        }
        let fd = open(directory.appending(path: "control.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HeadsetError.lockUnavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            close(fd)
            throw reason == EWOULDBLOCK ? HeadsetError.busy : HeadsetError.lockUnavailable
        }
        descriptor = fd
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}
