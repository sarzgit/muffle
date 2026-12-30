import Darwin
import Foundation

/// The reminder survives a crash. An exclusive, nonblocking lock keeps another
/// instance from acknowledging it while this instance still owns the change.
final class Interruption {
    private static let signature = Data("Muffle Blood Quick Listen v1\n".utf8)
    private var active: FileHandle?
    private let parent: URL
    private let name: String

    init(file: URL) {
        parent = file.deletingLastPathComponent()
        name = file.lastPathComponent
    }

    /// The app supplies an immediate child of its Application Support directory.
    /// Existing trial folders can be 0755. Never follow a substituted app folder.
    private func directory(create: Bool) throws -> Int32? {
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
        let folder = parent.lastPathComponent
        guard parent.isFileURL, !parent.path.utf8.contains(0),
              [folder, name].allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.utf8.contains(0)
              })
        else { throw CocoaError(.fileReadUnknown) }
        let anchor = open(parent.deletingLastPathComponent().path, flags)
        guard anchor >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        defer { close(anchor) }
        if create, mkdirat(anchor, folder, 0o700) != 0, errno != EEXIST {
            throw CocoaError(.fileWriteUnknown)
        }
        let fd = openat(anchor, folder, flags)
        guard fd >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        var info = stat(), volume = statfs()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7022 == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    var pending: Bool {
        do {
            guard let dir = try directory(create: false) else { return false }
            defer { close(dir) }
            var info = stat()
            return fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
        } catch { return true }
    }

    private func locked(_ flags: Int32, in dir: Int32) throws -> FileHandle {
        let fd = openat(dir, name, flags | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func mark() throws {
        guard let dir = try directory(create: true) else { throw CocoaError(.fileWriteUnknown) }
        defer { close(dir) }
        let handle = try locked(O_RDWR | O_CREAT | O_EXCL, in: dir)
        do {
            try handle.write(contentsOf: Self.signature)
            try handle.synchronize()
            active = handle
        } catch {
            try? removeOwnedFile(handle, in: dir)
            throw error
        }
    }

    func abandon() { active = nil }

    private func removeOwnedFile(_ handle: FileHandle, in dir: Int32) throws {
        var opened = stat(), current = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0, fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino, current.st_uid == geteuid(),
              current.st_nlink == 1, current.st_mode & 0o7022 == 0,
              current.st_mode & S_IFMT == S_IFREG, unlinkat(dir, name, 0) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func clear() throws {
        defer { abandon() }
        guard let dir = try directory(create: false) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(dir) }
        let handle = try active ?? locked(O_RDONLY, in: dir)
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7022 == 0,
              info.st_size == Self.signature.count else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: 0)
        guard try handle.read(upToCount: Self.signature.count + 1) == Self.signature else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try removeOwnedFile(handle, in: dir)
    }
}
