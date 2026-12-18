import AppKit
import MachO
import Security

struct SceneApplication: Equatable, Codable, Sendable {
    var name: String
    private let path: String
    private let identifier: String
    private let team: String?
    private let requirement: Data
    private let selectionID: UUID

    private var rejectionKey: String { "rejectedSceneApp.\(selectionID.uuidString)" }

    enum Failure: LocalizedError {
        case invalid, changed, launch

        var errorDescription: String? {
            switch self {
            case .invalid: "Choose a signed app on this Mac."
            case .changed: "Couldn’t verify the app. Choose it again in the Scene editor."
            case .launch: "macOS couldn’t open the app. Choose it again in the Scene editor."
            }
        }
    }

    static func select(_ url: URL) async throws -> Self {
        try await Task.detached(priority: .userInitiated) {
            try inspect(url, matching: nil).application
        }.value
    }

    @MainActor func launch(whileCurrent: @MainActor () -> Bool) async throws {
        try await launch(defaults: .standard) { url in
            guard whileCurrent() else { throw CancellationError() }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.allowsRunningApplicationSubstitution = false
            configuration.promptsUserIfNeeded = false
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }

    @MainActor func launch(defaults: UserDefaults, open: @MainActor (URL) async throws -> Void) async throws {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard !defaults.bool(forKey: rejectionKey) else { throw Failure.changed }
        do {
            let checked = try await Task.detached(priority: .userInitiated) {
                try Self.inspect(url, matching: self).files
            }.value
            try Task.checkCancellation()
            guard !defaults.bool(forKey: rejectionKey), try checked.unchanged() else { throw Failure.changed }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            defaults.set(true, forKey: rejectionKey)
            throw Failure.changed
        }
        do {
            try await open(url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            defaults.set(true, forKey: rejectionKey)
            throw Failure.launch
        }
    }

    var needsReselection: Bool { UserDefaults.standard.bool(forKey: rejectionKey) }

    /// Recreate the static code object on every check. Bundle and NSWorkspace metadata can be cached.
    private static func inspect(_ url: URL, matching saved: Self?) throws -> (application: Self, files: CheckedFiles) {
        guard url.isFileURL, url.pathExtension.lowercased() == "app", url.path.hasPrefix("/"),
              try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw Failure.invalid }
        let bundle = try CheckedFile(url, type: S_IFDIR)
        let metadata = try CheckedFile(url.appendingPathComponent("Contents/Info.plist"), type: S_IFREG)
        let binaries = try CheckedFile(url.appendingPathComponent("Contents/MacOS"), type: S_IFDIR)
        let none = SecCSFlags()
        var code: SecStaticCode?
        var required: SecRequirement?
        var trusted: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple generic" as CFString, none, &trusted) == errSecSuccess,
              let trusted, SecStaticCodeCreateWithPath(url as CFURL, none, &code) == errSecSuccess, let code else {
            throw Failure.invalid
        }
        if let saved {
            guard saved.path == url.path,
                  SecRequirementCreateWithData(saved.requirement as CFData, none, &required) == errSecSuccess,
                  required != nil else { throw Failure.changed }
        }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
            | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        var info: CFDictionary?
        var designated: SecRequirement?
        var data: CFData?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any],
              let signature = info[kSecCodeInfoFlags as String] as? UInt32,
              signature & SecCodeSignatureFlags.adhoc.rawValue == 0,
              let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate], !certificates.isEmpty,
              let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundlePackageType"] as? String == "APPL",
              let identifier = plist["CFBundleIdentifier"] as? String, !identifier.isEmpty,
              let executable = plist["CFBundleExecutable"] as? String, !executable.contains("/"),
              let binary = info[kSecCodeInfoMainExecutable as String] as? URL,
              binary.path == url.appendingPathComponent("Contents/MacOS/\(executable)").path,
              SecCodeCopyDesignatedRequirement(code, none, &designated) == errSecSuccess, let designated,
              SecRequirementCopyData(designated, none, &data) == errSecSuccess, let data
        else { throw Failure.invalid }

        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        if let saved, saved.identifier != identifier || saved.team != team { throw Failure.changed }
        let files = CheckedFiles(items: [bundle, metadata, binaries, try CheckedFile(binary, type: S_IFREG)])
        let handle = try FileHandle(forReadingFrom: binary)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 4), header.count == 4,
              [MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64, FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64]
                .contains(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }),
              SecStaticCodeCheckValidity(code, flags, trusted) == errSecSuccess,
              required == nil || SecStaticCodeCheckValidity(code, flags, required) == errSecSuccess,
              try files.unchanged() else { throw Failure.invalid }
        let application = Self(name: url.deletingPathExtension().lastPathComponent, path: url.path,
                               identifier: identifier, team: team, requirement: data as Data, selectionID: UUID())
        return (application, files)
    }

    /// Allow updates between activations, but reject path substitutions during validation.
    private struct CheckedFile: Equatable {
        let url: URL
        let type: mode_t
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int

        init(_ url: URL, type: mode_t) throws {
            var attributes = stat()
            guard let resolved = realpath(url.path, nil) else { throw Failure.invalid }
            defer { free(resolved) }
            guard String(cString: resolved) == url.path, lstat(url.path, &attributes) == 0,
                  attributes.st_mode & S_IFMT == type else { throw Failure.invalid }
            self.url = url
            self.type = type
            device = attributes.st_dev
            inode = attributes.st_ino
            seconds = attributes.st_ctimespec.tv_sec
            nanoseconds = attributes.st_ctimespec.tv_nsec
        }
    }

    private struct CheckedFiles {
        let items: [CheckedFile]

        func unchanged() throws -> Bool {
            try items.allSatisfy { try CheckedFile($0.url, type: $0.type) == $0 }
        }
    }
}
