import AppKit
import Darwin

/// Offers to move Muffle into Applications when it's opened from Downloads, the Desktop or a disk
/// image. Apps run from there get "translocated" by macOS (run from a random read-only copy), which
/// breaks Open at login, and it's easy to forget they were never installed.
@MainActor
enum AppMover {
    private static let skipKey = "SkipMoveToApplications"

    /// Asks when needed. Returns true when Muffle is moving and about to quit.
    static func offerIfNeeded(
        quit: () -> Void = { AppDelegate.model.disconnect(); NSApp.terminate(nil) }
    ) -> Bool {
        let running = Bundle.main.bundleURL
        guard needsMove(running), !UserDefaults.standard.bool(forKey: skipKey) else { return false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move Muffle to your Applications folder?"
        alert.informativeText = "Muffle needs to be in Applications to open at login and to update cleanly."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: skipKey) }
        guard answer == .alertFirstButtonReturn else { return false }

        do {
            let destination = try move(from: originalURL(of: running))
            do {
                try relaunch(at: destination, quit: quit)
            } catch {
                let failed = NSAlert()
                failed.messageText = "Muffle moved but couldn’t restart"
                failed.informativeText = "Quit this copy and open \(destination.path)."
                failed.runModal()
                return false
            }
            return true
        } catch {
            let failed = NSAlert()
            failed.messageText = "Couldn't move Muffle"
            failed.informativeText = "Drag Muffle into your Applications folder in Finder instead.\n\n\(error.localizedDescription)"
            failed.runModal()
            return false
        }
    }

    /// Only for the places a download lands: translocated, Downloads, Desktop, or a read-only volume
    /// such as a mounted disk image. Builds run from a project folder are left alone.
    static func needsMove(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        if inApplications(path) { return false }
        if isTranslocated(url) { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/Downloads/") || path.hasPrefix(home + "/Desktop/") { return true }
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        return readOnly == true
    }

    static func inApplications(_ path: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
    }

    /// Copies the app into /Applications (or ~/Applications when that isn't writable), replacing an
    /// previous copy only after the new one is safely staged, then puts the downloaded copy in the
    /// Trash unless it's on a read-only disk image.
    private static func move(from source: URL) throws -> URL {
        let files = FileManager.default
        let system = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let user = files.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let folder = files.isWritableFile(atPath: system.path) ? system : user
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(source.lastPathComponent)

        // Stage in a fresh folder that macOS creates for this one replacement, on the same volume
        // as the destination. Muffle owns everything in it, so cleanup can never touch anything
        // else, and the final step can be an atomic swap.
        let work = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        // Removed at the end only while it holds nothing but Muffle's own copies.
        var keepWork = false
        defer { if !keepWork { try? files.removeItem(at: work) } }
        let staged = work.appendingPathComponent(destination.lastPathComponent)
        try files.copyItem(at: source, to: staged)
        // The user already approved this download when they opened it; without the quarantine flag
        // the installed copy opens from where it is instead of being translocated again.
        removeQuarantine(at: staged)

        if files.fileExists(atPath: destination.path) {
            // Only replace Muffle, never another app that happens to share the name.
            let existingID = Bundle(url: destination)?.bundleIdentifier
            guard existingID == Bundle.main.bundleIdentifier else { throw MoveError.otherAppInTheWay(destination) }
            // Swap the two in one atomic step (RENAME_SWAP never overwrites anything): the new app
            // takes the installed name and the old one moves into the private folder. If the swap
            // fails, nothing has changed. The old copy then goes to the Trash, where it stays
            // recoverable, before the private folder is removed.
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
            // If something else took the destination between the check and the swap, put it back.
            guard Bundle(url: staged)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) != 0 { keepWork = true }
                throw MoveError.otherAppInTheWay(destination)
            }
            do {
                try files.trashItem(at: staged, resultingItemURL: nil)
            } catch {
                // No Trash available: keep the old copy beside the new one rather than deleting it,
                // and if even that fails, leave the private folder (and the copy in it) alone.
                let previous = folder.appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent) (previous).app")
                if (try? files.moveItem(at: staged, to: previous)) == nil { keepWork = true }
            }
        } else {
            // moveItem refuses to overwrite, so an item appearing here meanwhile is left alone.
            try files.moveItem(at: staged, to: destination)
        }

        trashSource(source)
        return destination
    }

    /// The downloaded copy goes to the Trash, unless it's on a read-only disk image.
    private static func trashSource(_ source: URL) {
        let readOnly = (try? source.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        if readOnly != true { try? FileManager.default.trashItem(at: source, resultingItemURL: nil) }
    }

    enum MoveError: LocalizedError {
        case otherAppInTheWay(URL)

        var errorDescription: String? {
            switch self {
            case .otherAppInTheWay(let url):
                return "Another app named \(url.lastPathComponent) is already in \(url.deletingLastPathComponent().path)."
            }
        }
    }

    private static func removeQuarantine(at url: URL) {
        let attribute = "com.apple.quarantine"
        removexattr(url.path, attribute, XATTR_NOFOLLOW)
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in walker { removexattr(item.path, attribute, XATTR_NOFOLLOW) }
    }

    /// Quits first, so this copy lets go of the headphones and the lock, then opens the installed copy.
    static func relaunch(at destination: URL, run: (Process) throws -> Void = { try $0.run() },
                         quit: () -> Void) throws {
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/bin/sh")
        opener.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", destination.path]
        try run(opener)
        quit()
    }

    // MARK: - Translocation

    // These live in the Security framework but aren't in its public headers, so they're looked up at
    // run time. If they're missing, Muffle treats the app as not translocated and uses its own path.
    private typealias IsTranslocated = @convention(c) (CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool
    private typealias OriginalPath = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?

    private static let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY)

    static func isTranslocated(_ url: URL) -> Bool {
        guard let symbol = dlsym(security, "SecTranslocateIsTranslocatedURL") else { return false }
        var result = false
        let check = unsafeBitCast(symbol, to: IsTranslocated.self)
        return check(url as CFURL, &result, nil) && result
    }

    /// Where the user actually put the app (e.g. ~/Downloads/Muffle.app), not the translocated copy.
    static func originalURL(of url: URL) -> URL {
        guard isTranslocated(url), let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return url }
        let original = unsafeBitCast(symbol, to: OriginalPath.self)
        return original(url as CFURL, nil)?.takeRetainedValue() as URL? ?? url
    }
}
