import Foundation
import Testing
@testable import MuffleApp

@MainActor
struct ReleaseTests {
    private func locations() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: Startup.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return (root, folder.appending(path: "QuickListen.v1"))
    }

    @Test func unreadablePreferencesCannotSuppressRecovery() throws {
        let (root, _) = try locations()
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appending(path: "test.plist")
        #expect(try !Startup.savedWarning(in: root, domain: "test"))
        let valid = try PropertyListSerialization.data(fromPropertyList: [Startup.warning: true],
                                                       format: .binary, options: 0)
        try valid.write(to: plist)
        #expect(try Startup.savedWarning(in: root, domain: "test"))
        try Data("invalid".utf8).write(to: plist)
        #expect(throws: (any Error).self) { try Startup.savedWarning(in: root, domain: "test") }
        try FileManager.default.removeItem(at: plist)
        try FileManager.default.createSymbolicLink(at: plist, withDestinationURL: root)
        #expect(throws: (any Error).self) { try Startup.savedWarning(in: root, domain: "test") }
    }

    @Test func recoveryChecksPersistedDefaultsAndRejectsBadFiles() throws {
        let (root, file) = try locations()
        defer { try? FileManager.default.removeItem(at: root) }
        let domain = "test"
        let defaults = RecoveryDefaults(directory: root)
        try defaults.seed(domain: domain)
        let persisted = try Startup.savedWarning(in: root, domain: domain)
        try #require(persisted)
        #expect(!Startup.recover(defaults: defaults, domain: domain, file: file,
                                 preferences: root, confirm: { false }))
        #expect(Startup.recover(defaults: defaults, domain: domain, file: file,
                                preferences: root, confirm: { true }))
        #expect(defaults.values[Startup.warning] == nil)
        #expect(try !Startup.savedWarning(in: root, domain: domain))
        #expect(defaults.values["sentinel"] as? String == "keep")

        // The backing file can retain a confirmed warning after a successful
        // domain update. A new launch still has to check that file.
        try defaults.seed(domain: domain)
        defaults.delayFlush = true
        #expect(Startup.recover(defaults: defaults, domain: domain, file: file,
                                preferences: root, confirm: { true }))
        #expect(defaults.values[Startup.warning] == nil)
        #expect(try Startup.savedWarning(in: root, domain: domain))
        #expect(!Startup.recover(defaults: defaults, domain: domain, file: file,
                                 preferences: root, confirm: { false }))
        defaults.delayFlush = false
        #expect(defaults.synchronize())
        #expect(try !Startup.savedWarning(in: root, domain: domain))

        let corrupt = root.appending(path: domain + ".plist")
        try Data("invalid".utf8).write(to: corrupt)
        var prompts = 0
        for linked in [false, true] {
            if linked {
                try FileManager.default.removeItem(at: corrupt)
                try FileManager.default.createSymbolicLink(at: corrupt, withDestinationURL: file)
            }
            #expect(!Startup.recover(defaults: defaults, domain: domain, file: file,
                                     preferences: root, confirm: { prompts += 1; return true }))
        }
        #expect(prompts == 0)
    }

    @Test func untrustedDirectoriesCannotSupplyLockOrMissingMarker() throws {
        let (root, _) = try locations()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "shared")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for mode in [0o770, 0o707] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path)
            #expect(Startup.acquire(in: directory) == nil)
            #expect(throws: (any Error).self) { try Startup.savedWarning(in: directory, domain: "test") }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(try !Startup.savedWarning(in: directory, domain: "test"))
        let lock = try #require(Startup.acquire(in: directory))
        try lock.close()
    }

    @Test func singleOwner() throws {
        let (root, _) = try locations()
        defer { try? FileManager.default.removeItem(at: root) }
        let lock = try #require(Startup.acquire(in: root))
        #expect(Startup.acquire(in: root) == nil)
        try lock.close()
        let next = try #require(Startup.acquire(in: root))
        try next.close()
    }

    @Test(arguments: [0, 1, 2, 3])
    func recoveryChecksBothModes(_ mask: Int) throws {
        let domain = "test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let (root, file) = try locations()
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let marker = Interruption(file: file)
        if mask & 1 != 0 { defaults.set(true, forKey: Startup.warning) }
        if mask & 2 != 0 { try marker.mark(); marker.abandon() }
        var prompts = 0
        let allowed = Startup.recover(defaults: defaults, domain: domain, file: file) {
            prompts += 1
            return false
        }
        #expect(allowed == (mask == 0))
        #expect(prompts == (mask == 0 ? 0 : 1))
        #expect(marker.pending == (mask & 2 != 0))
        #expect(defaults.bool(forKey: Startup.warning) == (mask & 1 != 0))
        #expect(Startup.recover(defaults: defaults, domain: domain, file: file, confirm: { true }))
        #expect(!marker.pending && !defaults.bool(forKey: Startup.warning))
    }

    @Test func unsafeOrLockedMarkerBlocksBothModes() throws {
        let domain = "test." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let (root, file) = try locations()
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(true, forKey: Startup.warning)
        let marker = Interruption(file: file)
        try marker.mark()
        #expect(!Startup.recover(defaults: defaults, domain: domain, file: file, confirm: { true }))
        #expect(marker.pending && defaults.bool(forKey: Startup.warning))
        try marker.clear()
        try Data("invalid".utf8).write(to: file)
        #expect(!Startup.recover(defaults: defaults, domain: domain, file: file, confirm: { true }))
        #expect(marker.pending && defaults.bool(forKey: Startup.warning))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root)
        #expect(!Startup.recover(defaults: defaults, domain: domain, file: file, confirm: { true }))
        #expect(marker.pending)
    }
}

/// Use a real temporary plist with deterministic cfprefsd-style delayed
/// writeback. Never create preferences in the test user's domain.
private final class RecoveryDefaults: UserDefaults {
    var values: [String: Any] = [:]
    var delayFlush = false
    private let directory: URL
    private var domain = ""

    init(directory: URL) {
        self.directory = directory
        super.init(suiteName: nil)!
    }

    func seed(domain: String) throws {
        self.domain = domain
        values = ["QuickListenInterrupted.v1": true, "sentinel": "keep"]
        try write()
    }

    override func persistentDomain(forName name: String) -> [String: Any]? {
        name == domain ? values : nil
    }

    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }

    private func write() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try data.write(to: directory.appending(path: domain + ".plist"), options: .atomic)
    }

    override func synchronize() -> Bool {
        if delayFlush { return true }
        do { try write(); return true } catch { return false }
    }
}
