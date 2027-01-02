import BloodBridge
import BloodMuffle
import CoreAudio
import CryptoKit
import Darwin
import Foundation
@testable import MuffleLink
import MuffleWire
import Testing
@testable import MuffleApp

// Frozen v0.2.2 (commit 9b60f06f) Decodable reader schemas for authentic downgrade testing (A-S3-13).
private struct FrozenV022DeviceRecord: Decodable, Equatable {
    let id: String
    let alias: String
    let historyEnabled: Bool
    let historyPaused: Bool
    let batteryEnabled: Bool
    let batteryPaused: Bool
    let createdAt: Date
    let lastSeenAt: Date
    // Intentionally omits `calibrationNoticeShown` (added in v0.3.0).
}

private struct FrozenV022IndexFile: Decodable, Equatable {
    let schemaVersion: Int
    let nextAliasNumber: Int
    let devices: [FrozenV022DeviceRecord]
}

private struct FrozenV022HeldOutRun: Decodable, Equatable {
    let predictedLowHours: Int
    let predictedHighHours: Int
    let actualHoursToEndpoint: Double
}

private struct FrozenV022DischargeSegment: Decodable, Equatable {
    let recordedAt: Date
    let durationSeconds: Double
    let dropPercent: Int
    let calibrationCheck: FrozenV022HeldOutRun?
}

private struct FrozenV022BatteryReading: Decodable, Equatable {
    let percent: Int
    let charging: Bool
    let recordedAt: Date
}

private struct FrozenV022BatteryFile: Decodable, Equatable {
    let schemaVersion: Int
    let segments: [FrozenV022DischargeSegment]
    let lastReading: FrozenV022BatteryReading?
}

private struct FrozenV022HourKey: Decodable, Equatable {
    let year: Int
    let month: Int
    let day: Int
    let hour: Int
    let utcOffsetSeconds: Int
}

private struct FrozenV022HourBucket: Decodable, Equatable {
    let key: FrozenV022HourKey
    let seconds: Double
}

private struct FrozenV022HistoryFile: Decodable, Equatable {
    let schemaVersion: Int
    let buckets: [FrozenV022HourBucket]
}

// Frozen v0.3.0 (commit 0f9e1ad8) Decodable reader schemas, independent of current app types (A-S3-13).
private struct FrozenV030DeviceRecord: Decodable, Equatable {
    let id: String
    let alias: String
    let historyEnabled: Bool
    let historyPaused: Bool
    let batteryEnabled: Bool
    let batteryPaused: Bool
    let calibrationNoticeShown: Bool?
    let createdAt: Date
    let lastSeenAt: Date
}

private struct FrozenV030IndexFile: Decodable, Equatable {
    let schemaVersion: Int
    let nextAliasNumber: Int
    let devices: [FrozenV030DeviceRecord]
}

private struct FrozenV030BatteryFile: Decodable, Equatable {
    let schemaVersion: Int
    let segments: [FrozenV022DischargeSegment]
    let lastReading: FrozenV022BatteryReading?
}

private struct FrozenV030HistoryFile: Decodable, Equatable {
    let schemaVersion: Int
    let buckets: [FrozenV022HourBucket]
}

@MainActor
@Suite("Stage 3 Persistence Hardening, Trust Chain, Round-Trip Migration, and Blood Parity")
struct Stage3PersistenceAndBloodTests {

    private func resetBridgeHooks() {
        BloodMetricsBridge.maxJSONBytesOverride = nil
        BloodMetricsBridge.encodeInitialCapacityOverride = nil
        BloodMetricsBridge.decodeHistoryJSONHook = nil
        BloodMetricsBridge.decodeBatteryJSONHook = nil
        BloodMetricsBridge.decodeIndexJSONHook = nil
        BloodMetricsBridge.hourUTCStartHook = nil
        BloodMetricsBridge.filterValidHistoryHook = nil
        BloodMetricsBridge.mergePruneHistoryHook = nil
        BloodMetricsBridge.pruneBatterySegmentsHook = nil
        BloodMetricsBridge.evaluateBatteryHook = nil
        BloodMetricsBridge.predictBatteryHook = nil
        BloodMetricsBridge.encodeHistoryJSONHook = nil
        BloodMetricsBridge.encodeBatteryJSONHook = nil
        BloodMetricsBridge.encodeIndexJSONHook = nil
        BloodScenesBridge.validateSceneHook = nil
        BloodScenesBridge.planTargetHook = nil
        BloodScenesBridge.planDiffHook = nil
        BloodScenesBridge.matchesHook = nil
        BloodScenesBridge.planStartupRecoveryHook = nil
    }

    // MARK: - 1. Salt Hardening: Symlinks, Loose Mode, Oversized Salt, Failed fchmod (A-S3-06)

    @Test("Symlinked, non-regular, loose-mode, oversized, or fchmod-failing salt.key fails closed and preserves existing material (A-S3-06)")
    func saltHardeningAndUnchangedIdentity() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let outside = dir.appendingPathComponent("outside-secret.key")
        let secret = Data(repeating: 0xAB, count: 32)
        try secret.write(to: outside)

        let metricsDir = dir.appendingPathComponent("Metrics", isDirectory: true)
        try FileManager.default.createDirectory(at: metricsDir, withIntermediateDirectories: true)
        let saltURL = metricsDir.appendingPathComponent("salt.key")

        // A. Symlink -> outside target
        try FileManager.default.createSymbolicLink(at: saltURL, withDestinationURL: outside)
        #expect(throws: MetricsStoreError.self) {
            _ = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }
        #expect(try Data(contentsOf: outside) == secret)

        // B. Broken symlink -> never creates target
        let brokenTarget = dir.appendingPathComponent("never-create-me.key")
        try FileManager.default.removeItem(at: saltURL)
        try FileManager.default.createSymbolicLink(at: saltURL, withDestinationURL: brokenTarget)
        #expect(throws: MetricsStoreError.self) {
            _ = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }
        #expect(!FileManager.default.fileExists(atPath: brokenTarget.path))

        // C. Directory substituted at salt.key
        try FileManager.default.removeItem(at: saltURL)
        try FileManager.default.createDirectory(at: saltURL, withIntermediateDirectories: true)
        #expect(throws: MetricsStoreError.self) {
            _ = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }

        // D. Loose permissions (0o644) on existing salt.key -> fails closed WITHOUT overwriting/regenerating
        try FileManager.default.removeItem(at: saltURL)
        try secret.write(to: saltURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: saltURL.path)
        #expect(throws: MetricsStoreError.self) {
            _ = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }
        #expect(try Data(contentsOf: saltURL) == secret)

        // Tightening permissions back to 0o600 recovers exact original identity
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: saltURL.path)
        let id1 = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        let expectedMAC = HMAC<SHA256>.authenticationCode(for: Data("aabbccddeeff".utf8), using: SymmetricKey(data: secret))
        let expectedID = expectedMAC.prefix(16).map { String(format: "%02x", $0) }.joined()
        #expect(id1 == expectedID)

        // E. Oversized salt (> 4096 bytes) -> fails closed WITHOUT overwriting/regenerating
        let oversized = Data(repeating: 0xCD, count: 5000)
        try FileManager.default.removeItem(at: saltURL)
        try oversized.write(to: saltURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: saltURL.path)
        #expect(throws: MetricsStoreError.self) {
            _ = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }
        #expect(try Data(contentsOf: saltURL) == oversized)

        // F. Failed fchmod on fresh salt creation fails closed and leaves zero temp/salt files
        let freshDir = dir.appendingPathComponent("FreshChmodFail", isDirectory: true)
        let failStore = MetricsStore(baseDirectory: freshDir)
        failStore.failNextChmod = true
        #expect(throws: MetricsStoreError.self) {
            _ = try failStore.deviceID(forRawAddress: "AA:BB:CC:DD:EE:FF")
        }
        #expect(!FileManager.default.fileExists(atPath: freshDir.appendingPathComponent("salt.key").path))
    }

    // MARK: - 2. Substituted Symlinks & Real-Directory Inode Replacement (A-S3-06)

    @Test("Substituted symlinked directories and swapped real-directory inodes fail closed with zero outside writes (A-S3-06)")
    func substitutedAndSwappedDirectoriesFailClosed() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let outside = dir.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        // A. Metrics/ symlink
        do {
            let metricsLink = dir.appendingPathComponent("MetricsLink")
            try FileManager.default.createSymbolicLink(at: metricsLink, withDestinationURL: outside)
            let store = MetricsStore(baseDirectory: metricsLink)
            #expect(throws: MetricsStoreError.self) { _ = try store.loadIndex() }
            #expect(throws: MetricsStoreError.self) { try store.saveIndex(MetricsIndexFile()) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }

        // B. Parent Muffle/ symlink
        do {
            let parentLink = dir.appendingPathComponent("MuffleLink")
            try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: outside)
            let store = MetricsStore(baseDirectory: parentLink.appendingPathComponent("Metrics", isDirectory: true))
            #expect(throws: MetricsStoreError.self) { try store.saveIndex(MetricsIndexFile()) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }

        // C. devices/ symlink
        do {
            let mDir = dir.appendingPathComponent("CaseC", isDirectory: true)
            try FileManager.default.createDirectory(at: mDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: mDir.appendingPathComponent("devices"), withDestinationURL: outside)
            let store = MetricsStore(baseDirectory: mDir)
            #expect(throws: MetricsStoreError.self) { try store.saveHistory(HistoryStoreFile(), deviceID: "dev1") }
            #expect(throws: MetricsStoreError.self) { _ = try store.loadBattery(deviceID: "dev1") }
            let sweep = await store.pruneFilesOnDisk(relativeTo: Date(), calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!sweep.errors.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        }

        // D. devices/<id>/ symlink
        do {
            let mDir = dir.appendingPathComponent("CaseD", isDirectory: true)
            let devsDir = mDir.appendingPathComponent("devices", isDirectory: true)
            try FileManager.default.createDirectory(at: devsDir, withIntermediateDirectories: true)
            let outsideHist = outside.appendingPathComponent("history.json")
            let sentinel = Data(#"{"buckets":[],"schemaVersion":1}"#.utf8)
            try sentinel.write(to: outsideHist)
            try FileManager.default.createSymbolicLink(at: devsDir.appendingPathComponent("dev-sym"), withDestinationURL: outside)
            let store = MetricsStore(baseDirectory: mDir)
            #expect(throws: MetricsStoreError.self) { _ = try store.loadHistory(deviceID: "dev-sym") }
            #expect(throws: MetricsStoreError.self) { try store.saveHistory(HistoryStoreFile(), deviceID: "dev-sym") }
            #expect(throws: MetricsStoreError.self) { try store.clearHistory(deviceID: "dev-sym") }
            #expect(try Data(contentsOf: outsideHist) == sentinel)
        }

        // E. Real-directory inode replacement: move devices/<id> aside and create a brand-new real directory
        // at the same path holding a byte-identical history.json -> MUST fail closed via (st_dev, st_ino)!
        do {
            let mDir = dir.appendingPathComponent("CaseRealSwap", isDirectory: true)
            let store = MetricsStore(baseDirectory: mDir)
            let b = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            try store.saveHistory(HistoryStoreFile(buckets: [b]), deviceID: "dev-swap")
            let origDevDir = mDir.appendingPathComponent("devices/dev-swap", isDirectory: true)
            let movedDir = dir.appendingPathComponent("moved-dev-swap", isDirectory: true)
            let bytes = try Data(contentsOf: store.historyURL(for: "dev-swap"))
            try FileManager.default.moveItem(at: origDevDir, to: movedDir)
            try FileManager.default.createDirectory(at: origDevDir, withIntermediateDirectories: false)
            try bytes.write(to: origDevDir.appendingPathComponent("history.json"))

            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: []), deviceID: "dev-swap")
            }
            #expect(try Data(contentsOf: origDevDir.appendingPathComponent("history.json")) == bytes)
        }
    }

    // MARK: - 3. Atomic Commit Interleaving (TOCTOU Creation, Replacement, Automatic Removal, A-S3-02)

    @Test("Concurrent external writes interleaved at validation-to-commit boundary survive across create, replace, and automatic remove (A-S3-02)")
    func atomicCommitInterleavingPreservesExternalContents() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // A. Creation race: destination absent at validate, external writer creates before renameatx_np(RENAME_EXCL)
        do {
            let sub = dir.appendingPathComponent("CreateRace", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let extPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":9,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":777}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .create(let url) = action {
                    try? extPayload.write(to: url, options: .atomic)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: []), deviceID: "dev-c")
            }
            #expect(try Data(contentsOf: store.historyURL(for: "dev-c")) == extPayload)
            #expect(store.protectionError(for: .history(deviceID: "dev-c")) != nil)
            // Trust MUST NOT have advanced: subsequent save without hook also fails closed!
            store.beforeCommitHook = nil
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: []), deviceID: "dev-c")
            }
            #expect(try Data(contentsOf: store.historyURL(for: "dev-c")) == extPayload)
        }

        // B. Replacement race: destination valid at validate, external writer replaces right before RENAME_SWAP
        do {
            let sub = dir.appendingPathComponent("ReplaceRace", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-r")

            let extPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":11,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":999}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .replace(let url) = action {
                    try? extPayload.write(to: url, options: .atomic)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: "dev-r")
            }
            // Atomic rollback restored exact external bytes and protected the file without advancing trust!
            #expect(try Data(contentsOf: store.historyURL(for: "dev-r")) == extPayload)
            #expect(store.protectionError(for: .history(deviceID: "dev-r")) != nil)
            store.beforeCommitHook = nil
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: "dev-r")
            }
            #expect(try Data(contentsOf: store.historyURL(for: "dev-r")) == extPayload)
        }

        // C. Automatic removal race: destination valid at validate, external writer replaces right before RENAME_EXCL
        do {
            let sub = dir.appendingPathComponent("RemoveRace", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-rm")
            let gen = store.currentGeneration(for: .history(deviceID: "dev-rm"))

            let extPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":12,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":888}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .remove(let url) = action {
                    try? extPayload.write(to: url, options: .atomic)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: "dev-rm", generation: gen, removeIfEmpty: true)
            }
            #expect(try Data(contentsOf: store.historyURL(for: "dev-rm")) == extPayload)
            #expect(store.protectionError(for: .history(deviceID: "dev-rm")) != nil)
        }

        // D. Rollback interleaving 1 (A-S3-02): live file becomes unreadable (symlink) during rollback check ->
        // displaced external file at tempName MUST NOT be unlinked!
        do {
            let sub = dir.appendingPathComponent("RollbackLiveReadFail", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-rb1")

            let extPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":13,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":555}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .replace(let url) = action {
                    try? extPayload.write(to: url, options: .atomic)
                }
            }
            store.beforeRollbackCheckHook = { url in
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "/nonexistent/outside.json")
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: "dev-rb1")
            }
            #expect(store.protectionError(for: .history(deviceID: "dev-rb1")) != nil)
            // Displaced external bytes MUST still survive in the directory (not unlinked)!
            let devDir = store.historyURL(for: "dev-rb1").deletingLastPathComponent()
            let entries = try FileManager.default.contentsOfDirectory(at: devDir, includingPropertiesForKeys: nil)
            let preserved = entries.contains { (try? Data(contentsOf: $0)) == extPayload }
            #expect(preserved)
        }

        // E. Rollback interleaving 2 (A-S3-02): a SECOND external writer replaces fileName between live digest check
        // and rollback RENAME_SWAP -> newer 2nd external file MUST stay at fileName AND 1st displaced file MUST NOT be unlinked!
        do {
            let sub = dir.appendingPathComponent("RollbackSecondWriterRace", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-rb2")

            let extPayload1 = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":444}],"schemaVersion":1}"#.utf8)
            let extPayload2 = Data(#"{"buckets":[{"key":{"day":18,"hour":15,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":666}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .replace(let url) = action {
                    try? extPayload1.write(to: url, options: .atomic)
                }
            }
            store.beforeRollbackSwapHook = { url in
                try? extPayload2.write(to: url, options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: "dev-rb2")
            }
            #expect(store.protectionError(for: .history(deviceID: "dev-rb2")) != nil)
            // Newer 2nd external file survives at destination AND 1st displaced external file was NOT unlinked!
            #expect(try Data(contentsOf: store.historyURL(for: "dev-rb2")) == extPayload2)
            let devDir = store.historyURL(for: "dev-rb2").deletingLastPathComponent()
            let entries = try FileManager.default.contentsOfDirectory(at: devDir, includingPropertiesForKeys: nil)
            let preservedFirst = entries.contains { (try? Data(contentsOf: $0)) == extPayload1 }
            #expect(preservedFirst)
        }

        // F. Rollback interleaving 3 (A-S3-02, A-S3-73): post-rollback tampering at tempName (broken symlink,
        // readable regular file with different bytes, OR readable regular file with identical B2 bytes on
        // another inode) MUST NOT trigger a second swap or promote the substituted temp file over the
        // restored canonical original; original canonical inode + contents survive reopening and sweeps!
        for subKind in ["brokenSymlink", "differentRegular", "identicalBytesOtherInode"] {
            final class InoBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value: ino_t = 0
                func set(_ v: ino_t) { lock.withLock { value = v } }
                func get() -> ino_t { lock.withLock { value } }
            }
            let sub = dir.appendingPathComponent("PostRollback-\(subKind)", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let id = "dev-rb3-\(subKind)"
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            let extPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":16,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":777}],"schemaVersion":1}"#.utf8)
            let foreignDiffPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":19,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":888}],"schemaVersion":1}"#.utf8)
            let origExtIno = InoBox()
            let subTempIno = InoBox()

            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    let extTmp = devDir.appendingPathComponent("ext-rb3-orig.tmp")
                    try? extPayload.write(to: extTmp)
                    _ = chmod(extTmp.path, 0o600)
                    var st = stat()
                    if lstat(extTmp.path, &st) == 0 { origExtIno.set(st.st_ino) }
                    _ = rename(extTmp.path, u.path)
                }
            }
            store.beforePostRollbackReadHook = { tempURL in
                if subKind == "brokenSymlink" {
                    try? FileManager.default.removeItem(at: tempURL)
                    try? FileManager.default.createSymbolicLink(atPath: tempURL.path, withDestinationPath: "/nonexistent/post-rb")
                } else {
                    let payload: Data
                    if subKind == "identicalBytesOtherInode" {
                        payload = (try? Data(contentsOf: tempURL)) ?? foreignDiffPayload
                    } else {
                        payload = foreignDiffPayload
                    }
                    let repl = devDir.appendingPathComponent("post-rb-sub-\(subKind).tmp")
                    try? payload.write(to: repl)
                    _ = chmod(repl.path, 0o600)
                    var st = stat()
                    if lstat(repl.path, &st) == 0 { subTempIno.set(st.st_ino) }
                    _ = rename(repl.path, tempURL.path)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
            store.beforeCommitHook = nil
            store.beforePostRollbackReadHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            // Restored original external file retained its EXACT canonical inode and bytes (no second swap!).
            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == origExtIno.get())
            #expect(try Data(contentsOf: url) == extPayload)

            // Reopening a fresh store reads original canonical contents intact, and substituted residue stays sealed!
            let reopened = MetricsStore(baseDirectory: sub)
            #expect(try reopened.loadHistory(deviceID: id).buckets.first?.seconds == 777)
            let entries = try FileManager.default.contentsOfDirectory(at: devDir, includingPropertiesForKeys: nil)
            #expect(entries.contains { $0.lastPathComponent.hasSuffix(".conflict.stage.tmp") })
            if subKind != "brokenSymlink" {
                let conflicts = entries.filter { $0.lastPathComponent.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                var cSt = stat()
                #expect(lstat(conflicts[0].path, &cSt) == 0)
                #expect(cSt.st_ino == subTempIno.get())
            }
        }

        // G. Automatic removal two-writer rollback race (A-S3-02, N-S3-R3-01):
        // External writer #1 replaces fileName before RENAME_EXCL; external writer #2 recreates fileName before
        // rollback RENAME_EXCL -> E2 stays at fileName, E1 stays preserved at stagedName (NEVER unlinked!),
        // tested for BOTH regular-file digest mismatch AND symlink/unreadable staged object!
        do {
            let sub = dir.appendingPathComponent("RemoveRollbackRaceRegular", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-rm2")
            let gen = store.currentGeneration(for: .history(deviceID: "dev-rm2"))

            let ext1 = Data(#"{"buckets":[{"key":{"day":18,"hour":17,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":111}],"schemaVersion":1}"#.utf8)
            let ext2 = Data(#"{"buckets":[{"key":{"day":18,"hour":18,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":222}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .remove(let url) = action {
                    try? ext1.write(to: url, options: .atomic)
                }
            }
            store.beforeRemoveRollbackHook = { url in
                try? ext2.write(to: url, options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: "dev-rm2", generation: gen, removeIfEmpty: true)
            }
            #expect(store.protectionError(for: .history(deviceID: "dev-rm2")) != nil)
            #expect(try Data(contentsOf: store.historyURL(for: "dev-rm2")) == ext2)
            let devDir = store.historyURL(for: "dev-rm2").deletingLastPathComponent()
            let entries = try FileManager.default.contentsOfDirectory(at: devDir, includingPropertiesForKeys: nil)
            #expect(entries.contains { (try? Data(contentsOf: $0)) == ext1 })
        }

        do {
            let sub = dir.appendingPathComponent("RemoveRollbackRaceSymlink", isDirectory: true)
            let store = MetricsStore(baseDirectory: sub)
            let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: "dev-rm3")
            let gen = store.currentGeneration(for: .history(deviceID: "dev-rm3"))

            let ext2 = Data(#"{"buckets":[{"key":{"day":18,"hour":19,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":333}],"schemaVersion":1}"#.utf8)
            store.beforeCommitHook = { action in
                if case .remove(let url) = action {
                    try? FileManager.default.removeItem(at: url)
                    try? FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "/nonexistent/ext-link")
                }
            }
            store.beforeRemoveRollbackHook = { url in
                try? ext2.write(to: url, options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: "dev-rm3", generation: gen, removeIfEmpty: true)
            }
            #expect(store.protectionError(for: .history(deviceID: "dev-rm3")) != nil)
            #expect(try Data(contentsOf: store.historyURL(for: "dev-rm3")) == ext2)
            let devDir = store.historyURL(for: "dev-rm3").deletingLastPathComponent()
            let entries = try FileManager.default.contentsOfDirectory(at: devDir, includingPropertiesForKeys: nil)
            let preservedSymlink = entries.contains { (try? FileManager.default.destinationOfSymbolicLink(atPath: $0.path)) == "/nonexistent/ext-link" }
            #expect(preservedSymlink)
        }
    }

    // MARK: - 4. Blood Failure Fail-Closed (Never Erase Persisted/In-Memory Records, A-S3-01)

    @Test("Blood trap, nonzero status, or oversized count never erases persisted or in-memory records across load, sweep, save, and shutdown (A-S3-01)")
    func bloodFailuresPreserveAllRecordsAndTrust() async throws {
        defer { resetBridgeHooks() }
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200)
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:09"
        let id = try seedStore.deviceID(forRawAddress: addr)
        let dev = MetricsDeviceRecord(
            id: id, alias: "WH-1000XM6",
            historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false,
            createdAt: start, lastSeenAt: start
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [dev]))
        let bucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 1800)
        let seg = DischargeSegment(recordedAt: start.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 10)
        try seedStore.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: id)
        try seedStore.saveBattery(BatteryStoreFile(segments: [seg], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: start)), deviceID: id)

        let origHistBytes = try Data(contentsOf: seedStore.historyURL(for: id))
        let origBatBytes = try Data(contentsOf: seedStore.batteryURL(for: id))

        let liveStore = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        await metrics.waitForRetentionSweep()
        metrics.connect(address: addr)
        #expect(metrics.historySummary(for: .day, deviceID: id).totalSeconds == 1800)

        enum FailureMode: CaseIterable { case entryFailure, trap, nonzeroStatus, oversizedCount }
        for mode in FailureMode.allCases {
            switch mode {
            case .entryFailure:
                BloodMetricsBridge.filterValidHistoryHook = { _, _ in throw BloodTrapError(code: -1, message: "blood_thread_enter failed") }
                BloodMetricsBridge.mergePruneHistoryHook = { _, _ in throw BloodTrapError(code: -1, message: "blood_thread_enter failed") }
                BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in throw BloodTrapError(code: -1, message: "blood_thread_enter failed") }
            case .trap:
                BloodMetricsBridge.filterValidHistoryHook = { _, _ in throw BloodTrapError(code: 7, message: "injected blood trap") }
                BloodMetricsBridge.mergePruneHistoryHook = { _, _ in throw BloodTrapError(code: 7, message: "injected blood trap") }
                BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in throw BloodTrapError(code: 7, message: "injected blood trap") }
            case .nonzeroStatus:
                BloodMetricsBridge.filterValidHistoryHook = { _, _ in muffle_core_wire_WireResult(status: 4, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 0) }
                BloodMetricsBridge.mergePruneHistoryHook = { _, _ in muffle_core_wire_WireResult(status: 4, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 0) }
                BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in muffle_core_wire_WireResult(status: 4, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 0) }
            case .oversizedCount:
                BloodMetricsBridge.filterValidHistoryHook = { _, _ in muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 99_999, required: 99_999) }
                BloodMetricsBridge.mergePruneHistoryHook = { _, _ in muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 99_999, required: 99_999) }
                BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 99_999, required: 99_999) }
            }

            // 1. Load under Blood failure preserves disk bytes, in-memory records, and trust
            let loadStore = MetricsStore(baseDirectory: dir)
            let loadedHist = try loadStore.loadHistory(deviceID: id)
            let loadedBat = try loadStore.loadBattery(deviceID: id)
            #expect(loadedHist.buckets == [bucket])
            #expect(loadedBat.segments.count == 1)
            #expect(loadStore.protectionError(for: .history(deviceID: id)) == nil)
            #expect(loadStore.protectionError(for: .battery(deviceID: id)) == nil)

            // 2. Sweep under Blood failure MUST NOT unlink or overwrite disk, or drop in-memory records
            await metrics.enforceRetentionNow()
            #expect(try Data(contentsOf: liveStore.historyURL(for: id)) == origHistBytes)
            #expect(try Data(contentsOf: liveStore.batteryURL(for: id)) == origBatBytes)
            #expect(metrics.historySummary(for: .day, deviceID: id).totalSeconds == 1800)
            #expect(liveStore.protectionError(for: .history(deviceID: id)) == nil)
            #expect(liveStore.protectionError(for: .battery(deviceID: id)) == nil)

            // 3. Pending save + shutdown on an isolated session under Blood failure preserves disk bytes and trust
            let saveStore = MetricsStore(baseDirectory: dir)
            let saveMetrics = ListeningMetrics(store: saveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .milliseconds(5))
            saveMetrics.connect(address: addr)
            saveMetrics.sampleBattery(Battery(percent: 72, charging: false))
            try await Task.sleep(for: .milliseconds(40))
            #expect(try Data(contentsOf: saveStore.historyURL(for: id)) == origHistBytes)
            #expect(try Data(contentsOf: saveStore.batteryURL(for: id)) == origBatBytes)
            saveMetrics.stop()
            #expect(try Data(contentsOf: saveStore.historyURL(for: id)) == origHistBytes)
            #expect(try Data(contentsOf: saveStore.batteryURL(for: id)) == origBatBytes)
            #expect(saveStore.protectionError(for: .history(deviceID: id)) == nil)
            #expect(saveStore.protectionError(for: .battery(deviceID: id)) == nil)
        }

        // Shutdown of primary live session while merge/prune still fails preserves disk bytes and in-memory state
        metrics.sampleBattery(Battery(percent: 72, charging: false))
        metrics.stop()
        #expect(try Data(contentsOf: liveStore.historyURL(for: id)) == origHistBytes)
        #expect(try Data(contentsOf: liveStore.batteryURL(for: id)) == origBatBytes)
        #expect(liveStore.protectionError(for: .history(deviceID: id)) == nil)
        #expect(liveStore.protectionError(for: .battery(deviceID: id)) == nil)

        // Clear hooks -> original records are 100% intact!
        resetBridgeHooks()
        #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [bucket])
        #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).segments.count == 1)

        // Second-call-only Blood failure proof (A-S3-01):
        // Load succeeds (call #1), next prune/export fails exclusively on call #2, recover, record new data, shut down ->
        // BOTH original and new records MUST survive on disk!
        final class LockedCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }
        let histCounter = LockedCounter()
        let batCounter = LockedCounter()
        BloodMetricsBridge.filterValidHistoryHook = { _, _ in
            if histCounter.next() == 2 {
                throw BloodTrapError(code: 7, message: "second-call-only trap")
            }
            return nil // Fall through to real Blood call
        }
        BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in
            if batCounter.next() == 2 {
                throw BloodTrapError(code: 7, message: "second-call-only trap")
            }
            return nil // Fall through to real Blood call
        }

        let audio2 = FakeCoreAudioBackend()
        let secondClock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let secondStore = MetricsStore(baseDirectory: dir)
        let secondMetrics = ListeningMetrics(store: secondStore, clock: secondClock, audioBackend: audio2, saveDebounceDelay: .seconds(60))
        secondMetrics.connect(address: addr)
        // Call #1 succeeded in ensureLoaded; existing records are loaded in memory (no redundant 2nd prune in init!).
        #expect(secondMetrics.historySummary(for: .day, deviceID: id).totalSeconds == 1800)
        // Call #2 fails during sweep -> preserves disk, memory, and trust!
        await secondMetrics.enforceRetentionNow()
        #expect(secondStore.protectionError(for: .history(deviceID: id)) == nil)
        #expect(secondStore.protectionError(for: .battery(deviceID: id)) == nil)
        // Recover, record new history AND battery observations, and shut down -> BOTH old and new records survive on disk!
        resetBridgeHooks()
        let dashAddr = addr.replacingOccurrences(of: ":", with: "-")
        audio2.devices = [
            CoreAudioDeviceInfo(id: 1, uid: "\(dashAddr):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        audio2.processes = [
            CoreAudioProcessOutputInfo(id: 10, isRunningOutput: true, outputDeviceIDs: [1])
        ]
        audio2.trigger(selector: kAudioHardwarePropertyDevices)
        await settleMainActor()
        secondClock.advanceBoth(seconds: 600)
        secondMetrics.sampleBattery(Battery(percent: 68, charging: false))
        secondClock.advanceBoth(seconds: 600)
        secondMetrics.sampleBattery(Battery(percent: 58, charging: false))
        #expect(secondMetrics.checkpointActiveHistory() == 1200)
        secondMetrics.stop()

        let verifyHist = try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id)
        let verifyBat = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
        let totalHistSec = verifyHist.buckets.reduce(0.0) { $0 + $1.seconds }
        #expect(verifyHist.buckets.contains(bucket))
        #expect(totalHistSec >= 2999.0)
        #expect(verifyBat.segments.count == 2)
        #expect(verifyBat.lastReading?.percent == 58)

        // Throwing initializers propagate Blood failure cleanly (never silently install empty tracker/learner).
        BloodMetricsBridge.filterValidHistoryHook = { _, _ in throw BloodTrapError(code: 7, message: "init trap") }
        BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in throw BloodTrapError(code: 7, message: "init trap") }
        #expect(throws: Error.self) { _ = try HistoryTracker(clock: secondClock, checkedBuckets: [bucket]) }
        #expect(throws: Error.self) {
            _ = try BatteryLearner(clock: secondClock, checkedFile: BatteryStoreFile(segments: [seg], lastReading: nil))
        }
    }

    // MARK: - 5. A-PLN-01 Exact Sequence & A4-PLN-01 + A-S3-12 Intermediate Disk Verification

    @Test("Valid same-schema external replacement survives retention sweep, pending stale save, and shutdown (A-PLN-01)")
    func validSameSchemaExternalReplacementSurvivesSweepPendingSaveAndShutdown() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200)
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)

        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: backend, saveDebounceDelay: .seconds(60))
        metrics.connect(address: "AA:BB:CC:DD:EE:01")
        let id = try #require(metrics.devices.first?.id)
        metrics.setHistoryEnabled(true, for: id)
        metrics.setBatteryEnabled(true, for: id)
        await metrics.waitForRetentionSweep()

        let initialBucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let initialSeg = DischargeSegment(recordedAt: start.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 5)
        try store.saveHistory(HistoryStoreFile(buckets: [initialBucket]), deviceID: id)
        try store.saveBattery(BatteryStoreFile(segments: [initialSeg], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: start)), deviceID: id)

        metrics.sampleBattery(Battery(percent: 68, charging: false))
        backend.devices = [CoreAudioDeviceInfo(id: 1, uid: "AA-BB-CC-DD-EE-01:output", transportType: 0x626C7565, outputStreamCount: 1, isRunningSomewhere: true)]
        backend.processes = [CoreAudioProcessOutputInfo(id: 10, isRunningOutput: true, outputDeviceIDs: [1])]
        backend.trigger(selector: 0x64657623)
        await settleMainActor()
        clock.advanceBoth(seconds: 300)
        _ = metrics.checkpointActiveHistory()
        #expect(metrics.pendingSaveCount == 2)

        let externalBattery = Data(#"{"lastReading":{"charging":false,"percent":99,"recordedAt":"2026-12-18T12:05:00Z"},"schemaVersion":1,"segments":[]}"#.utf8)
        let externalHistory = Data(#"{"buckets":[{"key":{"day":18,"hour":11,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":2400}],"schemaVersion":1}"#.utf8)
        try externalBattery.write(to: store.batteryURL(for: id), options: .atomic)
        try externalHistory.write(to: store.historyURL(for: id), options: .atomic)

        await metrics.enforceRetentionNow()
        #expect(metrics.storageError != nil)
        #expect(store.protectionError(for: .battery(deviceID: id)) != nil)
        #expect(store.protectionError(for: .history(deviceID: id)) != nil)

        metrics.stop()
        #expect(try Data(contentsOf: store.batteryURL(for: id)) == externalBattery)
        #expect(try Data(contentsOf: store.historyURL(for: id)) == externalHistory)
    }

    @Test("Internal sweep mutates disk, advances trust, leaves fresh save pending, and shutdown preserves fresh observation (A4-PLN-01, A-S3-12)",
          arguments: [false, true])
    func internalSweepPreservesPendingFreshObservationAndRemovesExpired(keepOneValidSegment: Bool) async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200)
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:42"
        let id = try seedStore.deviceID(forRawAddress: addr)

        let device = MetricsDeviceRecord(
            id: id, alias: "WH-1000XM6",
            historyEnabled: true, historyPaused: false,
            batteryEnabled: true, batteryPaused: false,
            createdAt: start.addingTimeInterval(-40 * 86_400), lastSeenAt: start
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [device]))

        let soonExpired = DischargeSegment(recordedAt: start.addingTimeInterval(-29.5 * 86_400), durationSeconds: 3600, dropPercent: 10)
        let keptOld = DischargeSegment(recordedAt: start.addingTimeInterval(-2 * 86_400), durationSeconds: 3600, dropPercent: 10)
        try seedStore.saveBattery(BatteryStoreFile(segments: keepOneValidSegment ? [soonExpired, keptOld] : [soonExpired], lastReading: nil), deviceID: id)

        let liveStore = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        await metrics.waitForRetentionSweep()
        metrics.connect(address: addr)

        clock.advanceBoth(seconds: 86_400)
        metrics.sampleBattery(Battery(percent: 65, charging: false))
        #expect(metrics.pendingSaveCount == 1)

        // Step 1: Run internal sweep and verify INTERMEDIATE disk mutation BEFORE shutdown (A-S3-12)!
        await metrics.enforceRetentionNow()
        #expect(metrics.storageError == nil)
        #expect(metrics.pendingSaveCount == 1) // Fresh save is STILL pending!
        let batURL = liveStore.batteryURL(for: id)
        if keepOneValidSegment {
            let mid = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
            #expect(mid.segments.count == 1)
            #expect(mid.lastReading == nil) // Sweep rewrote disk without the still-pending 65% reading
        } else {
            #expect(!FileManager.default.fileExists(atPath: batURL.path)) // Sweep actually removed empty file
        }

        // Step 2: Shutdown flushes pending fresh 65% save against advanced trust!
        metrics.stop()
        #expect(metrics.storageError == nil)

        let readback = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
        #expect(readback.lastReading?.percent == 65)
        if keepOneValidSegment {
            #expect(readback.segments.count == 1)
            #expect(abs(readback.segments[0].recordedAt.timeIntervalSince(keptOld.recordedAt)) < 1.0)
        } else {
            #expect(readback.segments.isEmpty)
        }
    }

    // MARK: - 6. Transient Sweep Write Failure Recovery (A-S3-05)

    @Test("Transient write failure during internal sweep does not poison trust and recovers cleanly at shutdown (A-S3-05)")
    func transientSweepWriteFailureRecoversAtShutdown() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200)
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let seedStore = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:55"
        let id = try seedStore.deviceID(forRawAddress: addr)
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "WH-1000XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
        ]))
        let expiring = DischargeSegment(recordedAt: start.addingTimeInterval(-29.5 * 86_400), durationSeconds: 3600, dropPercent: 10)
        try seedStore.saveBattery(BatteryStoreFile(segments: [expiring], lastReading: nil), deviceID: id)

        let liveStore = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        await metrics.waitForRetentionSweep()
        metrics.connect(address: addr)

        clock.advanceBoth(seconds: 86_400)
        metrics.sampleBattery(Battery(percent: 61, charging: false))
        liveStore.failNextWriteError = "simulated ENOSPC"

        // Sweep encounters transient write error -> MUST NOT mark file protected!
        await metrics.enforceRetentionNow()
        #expect(metrics.storageError != nil)
        #expect(liveStore.protectionError(for: .battery(deviceID: id)) == nil)

        // Error clears before shutdown -> pending save succeeds and retains fresh 61% without expired segment!
        metrics.stop()
        let final = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
        #expect(final.lastReading?.percent == 61)
        #expect(final.segments.isEmpty)

        // Pending async save ITSELF encounters transient write failure, retains dirty generation, recovers, and commits at shutdown (A-S3-05)!
        let liveStore2 = MetricsStore(baseDirectory: dir)
        let clock2 = FakeMetricsClock(now: start.addingTimeInterval(90_000), monotonicSeconds: 20_000, timeZone: utc)
        let metrics2 = ListeningMetrics(store: liveStore2, clock: clock2, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .milliseconds(5))
        await metrics2.waitForRetentionSweep()
        metrics2.connect(address: addr)
        liveStore2.failNextWriteError = "simulated transient EIO on pending save"
        metrics2.sampleBattery(Battery(percent: 54, charging: false))
        for _ in 0..<80 where metrics2.storageError == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        // Async write ran and failed with retryable error -> NOT poisoned, dirty save STILL pending!
        #expect(metrics2.storageError != nil)
        #expect(liveStore2.protectionError(for: .battery(deviceID: id)) == nil)
        #expect(liveStore2.pendingSaveCount >= 1)
        #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 61)
        // Transient fault already cleared -> shutdown flushes retained dirty pending save!
        metrics2.stop()
        #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 54)

        // Stale async integrity failure returning AFTER an explicit user clear MUST NOT re-poison protection (A-S3-05)!
        // Test BOTH history and battery kinds: delayed failure -> clear -> fresh observation -> shutdown persists cleanly!
        do {
            let dirClear = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirClear) }
            let clearClock = FakeMetricsClock(now: start, monotonicSeconds: 1000, timeZone: utc)
            let clearStore = MetricsStore(baseDirectory: dirClear)
            let clearAddr = "AA:BB:CC:DD:EE:33"
            let clearID = try clearStore.deviceID(forRawAddress: clearAddr)
            try clearStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: clearID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
            ]))
            try clearStore.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            ]), deviceID: clearID)
            try clearStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: start)), deviceID: clearID)

            let clearAudio = FakeCoreAudioBackend()
            let clearMetrics = ListeningMetrics(store: clearStore, clock: clearClock, audioBackend: clearAudio, saveDebounceDelay: .milliseconds(5), retentionSweepInterval: .zero)
            clearMetrics.connect(address: clearAddr)

            // 1) Battery stale async integrity failure vs explicit clearBattery
            let batEntered = DispatchSemaphore(value: 0)
            let batRelease = DispatchSemaphore(value: 0)
            let batTarget = clearStore.batteryURL(for: clearID)
            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func claim() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
            }
            let batOnce = OnceGate()
            clearStore.beforeCommitHook = { action in
                guard case .replace(let u) = action, u == batTarget, batOnce.claim() else { return }
                // Inject external replacement so this async write returns an integrity failure!
                try? Data(#"{"lastReading":{"charging":false,"percent":99,"recordedAt":"2026-12-18T11:00:00Z"},"schemaVersion":1,"segments":[]}"#.utf8).write(to: u, options: .atomic)
                batEntered.signal()
                _ = batRelease.wait(timeout: .now() + .seconds(5))
            }
            clearMetrics.sampleBattery(Battery(percent: 68, charging: false))
            let batPaused = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: batEntered.wait(timeout: .now() + .seconds(2)) == .success)
                }
            }
            #expect(batPaused)
            // Release paused integrity failure right as clearBattery runs on StoreIO's serial queue
            DispatchQueue.global(qos: .userInitiated).async { batRelease.signal() }
            clearMetrics.clearBattery(for: clearID)
            try await Task.sleep(for: .milliseconds(30)) // let stale async continuation finish on MainActor
            // Neither store.lastError nor metrics.storageError may be re-poisoned after explicit clear (A-S3-05)!
            #expect(clearStore.lastError == nil)
            #expect(clearMetrics.storageError == nil)
            #expect(clearStore.protectionError(for: .battery(deviceID: clearID)) == nil)
            // Fresh observation + shutdown MUST succeed cleanly (stale failure did NOT re-poison protectedFromOverwrite)!
            clearStore.beforeCommitHook = nil
            clearClock.advanceBoth(seconds: 120)
            clearMetrics.sampleBattery(Battery(percent: 62, charging: false))

            // 2) History stale async integrity failure vs explicit clearHistory
            let histEntered = DispatchSemaphore(value: 0)
            let histRelease = DispatchSemaphore(value: 0)
            let histTarget = clearStore.historyURL(for: clearID)
            let histOnce = OnceGate()
            clearStore.beforeCommitHook = { action in
                guard case .replace(let u) = action, u == histTarget, histOnce.claim() else { return }
                try? Data(#"{"buckets":[{"key":{"day":18,"hour":11,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":999}],"schemaVersion":1}"#.utf8).write(to: u, options: .atomic)
                histEntered.signal()
                _ = histRelease.wait(timeout: .now() + .seconds(5))
            }
            let clearDashAddr = clearAddr.replacingOccurrences(of: ":", with: "-")
            clearAudio.devices = [
                CoreAudioDeviceInfo(id: 2, uid: "\(clearDashAddr):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
            ]
            clearAudio.processes = [
                CoreAudioProcessOutputInfo(id: 20, isRunningOutput: true, outputDeviceIDs: [2])
            ]
            clearAudio.trigger(selector: kAudioHardwarePropertyDevices)
            await settleMainActor()
            clearClock.advanceBoth(seconds: 300)
            _ = clearMetrics.checkpointActiveHistory()
            let histPaused = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: histEntered.wait(timeout: .now() + .seconds(2)) == .success)
                }
            }
            #expect(histPaused)
            DispatchQueue.global(qos: .userInitiated).async { histRelease.signal() }
            clearMetrics.clearHistory(for: clearID)
            try await Task.sleep(for: .milliseconds(30))
            // Neither store.lastError nor metrics.storageError may be re-poisoned after explicit clear (A-S3-05)!
            #expect(clearStore.lastError == nil)
            #expect(clearMetrics.storageError == nil)
            #expect(clearStore.protectionError(for: .history(deviceID: clearID)) == nil)
            clearStore.beforeCommitHook = nil
            clearAudio.trigger(selector: kAudioHardwarePropertyDevices)
            await settleMainActor()
            clearClock.advanceBoth(seconds: 420)
            clearMetrics.stop()

            #expect(try MetricsStore(baseDirectory: dirClear).loadBattery(deviceID: clearID).lastReading?.percent == 62)
            let finalHist = try MetricsStore(baseDirectory: dirClear).loadHistory(deviceID: clearID)
            #expect(finalHist.buckets.reduce(0.0) { $0 + $1.seconds } >= 419.0)
        }

        // Delayed retention sweep failure completing AFTER explicit clear MUST NOT republish cleared errors
        // into store.lastError or metrics.storageError, and fresh persistence must survive shutdown (A-S3-05)!
        do {
            let dirSweepClear = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirSweepClear) }
            let scClock = FakeMetricsClock(now: start, monotonicSeconds: 2000, timeZone: utc)
            let scStore = MetricsStore(baseDirectory: dirSweepClear)
            let scAddr = "AA:BB:CC:DD:EE:34"
            let scID = try scStore.deviceID(forRawAddress: scAddr)
            try scStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: scID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
            ]))
            try scStore.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            ]), deviceID: scID)
            try scStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: start)), deviceID: scID)

            let scAudio = FakeCoreAudioBackend()
            let scMetrics = ListeningMetrics(store: scStore, clock: scClock, audioBackend: scAudio, saveDebounceDelay: .milliseconds(5), retentionSweepInterval: .zero)
            scMetrics.connect(address: scAddr)

            // Corrupt BOTH history.json and battery.json externally so the disk sweep produces errors for both files,
            // then explicitly clear BOTH inside beforeSweepPublishHook right before the sweep publishes errors!
            try Data("{corrupt-hist".utf8).write(to: scStore.historyURL(for: scID), options: .atomic)
            try Data("{corrupt-bat".utf8).write(to: scStore.batteryURL(for: scID), options: .atomic)
            var sweepHookRan = false
            scStore.beforeSweepPublishHook = {
                sweepHookRan = true
                scMetrics.clearHistory(for: scID)
                scMetrics.clearBattery(for: scID)
            }
            await scMetrics.enforceRetentionNow()
            scStore.beforeSweepPublishHook = nil
            #expect(sweepHookRan)
            #expect(scStore.lastError == nil)
            #expect(scMetrics.storageError == nil)
            #expect(scStore.protectionError(for: .history(deviceID: scID)) == nil)
            #expect(scStore.protectionError(for: .battery(deviceID: scID)) == nil)

            // Fresh battery + history observations persist cleanly through shutdown and reopen!
            scClock.advanceBoth(seconds: 60)
            scMetrics.sampleBattery(Battery(percent: 58, charging: false))
            let scDash = scAddr.replacingOccurrences(of: ":", with: "-")
            scAudio.devices = [
                CoreAudioDeviceInfo(id: 3, uid: "\(scDash):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
            ]
            scAudio.processes = [
                CoreAudioProcessOutputInfo(id: 30, isRunningOutput: true, outputDeviceIDs: [3])
            ]
            scAudio.trigger(selector: kAudioHardwarePropertyDevices)
            await settleMainActor()
            scClock.advanceBoth(seconds: 540)
            scMetrics.stop()
            #expect(scStore.lastError == nil)
            #expect(scMetrics.storageError == nil)
            #expect(try MetricsStore(baseDirectory: dirSweepClear).loadBattery(deviceID: scID).lastReading?.percent == 58)
            let reopenedHist = try MetricsStore(baseDirectory: dirSweepClear).loadHistory(deviceID: scID)
            #expect(reopenedHist.buckets.reduce(0.0) { $0 + $1.seconds } >= 539.0)
        }

        // Mid-sweep concurrent explicit clear (N-S3-R5-01):
        // Pause `io.pruneFilesOnDisk` on `StoreIO.queue` AFTER `history.json` and BEFORE reading `batGen`.
        // Invoke `clearBattery(for:)` concurrently: pre-sync bumps gen G -> G+1, releases sweep right before
        // `queue.sync`, sweep captures G+1 on corrupt `battery.json`, then `removeBatterySync` clears and
        // re-bumps G+1 -> G+2 inside `queue.sync` -> pre-clear sweep error MUST be unconditionally dropped!
        do {
            let dirMid = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirMid) }
            let midClock = FakeMetricsClock(now: start, monotonicSeconds: 2500, timeZone: utc)
            let midStore = MetricsStore(baseDirectory: dirMid)
            let midAddr = "AA:BB:CC:DD:EE:35"
            let midID = try midStore.deviceID(forRawAddress: midAddr)
            try midStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: midID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
            ]))
            try midStore.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            ]), deviceID: midID)
            try midStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: start)), deviceID: midID)

            let midMetrics = ListeningMetrics(store: midStore, clock: midClock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .milliseconds(5), retentionSweepInterval: .zero)
            await midMetrics.waitForRetentionSweep()
            midMetrics.connect(address: midAddr)
            try Data("{corrupt-mid-sweep-bat".utf8).write(to: midStore.batteryURL(for: midID), options: .atomic)

            let sweepAtMidpoint = DispatchSemaphore(value: 0)
            let allowSweepContinue = DispatchSemaphore(value: 0)
            final class MidProbe: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                var releasedByHook = false
                var hookFired = false
                var observedGenAfterWake: UInt64 = 0
                var capturedCount = 0
                func claim() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
                func recordRelease(_ ok: Bool) { lock.withLock { releasedByHook = ok } }
                func recordCapturedGen(_ gen: UInt64) { lock.withLock { capturedCount += 1; if capturedCount == 1 { observedGenAfterWake = gen } } }
                func markHookFired() { lock.withLock { hookFired = true } }
                func snapshot() -> (released: Bool, hookFired: Bool, gen: UInt64, capturedCount: Int) {
                    lock.withLock { (releasedByHook, hookFired, observedGenAfterWake, capturedCount) }
                }
            }
            let midProbe = MidProbe()
            let genBeforeClear = midStore.currentGeneration(for: .battery(deviceID: midID))
            midStore.beforeSweepDeviceBatteryHook = { devID in
                guard devID == midID, midProbe.claim() else { return }
                sweepAtMidpoint.signal()
                let ok = allowSweepContinue.wait(timeout: .now() + .seconds(2)) == .success
                midProbe.recordRelease(ok)
            }
            midStore.onSweepBatteryGenCapturedHook = { devID, capturedGen in
                guard devID == midID else { return }
                midProbe.recordCapturedGen(capturedGen)
            }
            let sweepTask = Task { @MainActor in
                await midMetrics.enforceRetentionNow()
            }
            let reachedMidpoint = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: sweepAtMidpoint.wait(timeout: .now() + .seconds(2)) == .success)
                }
            }
            #expect(reachedMidpoint)

            // Because `protectionError(for:)` uses leaf locking instead of `queue.sync`, `clearBattery` bumps
            // generation (`G -> G+1`) and reaches `beforeRemoveSyncQueueHook` immediately without waiting for timeout!
            midStore.beforeRemoveSyncQueueHook = { kind in
                if kind == .battery(deviceID: midID) {
                    midProbe.markHookFired()
                    allowSweepContinue.signal()
                }
            }
            midMetrics.clearBattery(for: midID)
            midStore.beforeRemoveSyncQueueHook = nil
            await sweepTask.value
            midStore.beforeSweepDeviceBatteryHook = nil
            midStore.onSweepBatteryGenCapturedHook = nil

            let probeResult = midProbe.snapshot()
            #expect(probeResult.hookFired == true)
            #expect(probeResult.released == true)
            #expect(probeResult.capturedCount == 1)
            #expect(probeResult.gen == genBeforeClear + 1)
            #expect(midStore.currentGeneration(for: .battery(deviceID: midID)) == genBeforeClear + 2)
            #expect(midStore.lastError == nil)
            #expect(midMetrics.storageError == nil)
            #expect(midStore.protectionError(for: .battery(deviceID: midID)) == nil)

            // Fresh battery observation persists cleanly through shutdown!
            midClock.advanceBoth(seconds: 60)
            midMetrics.sampleBattery(Battery(percent: 51, charging: false))
            midMetrics.stop()
            #expect(midStore.lastError == nil)
            #expect(midMetrics.storageError == nil)
            #expect(try MetricsStore(baseDirectory: dirMid).loadBattery(deviceID: midID).lastReading?.percent == 51)
        }

        // Device-directory AND `devices/` subtree sweep failure recovery (A-S3-05):
        // 1) Replace `devices/<id>` with a symlink during sweep -> restore + clear both -> stale error filtered!
        do {
            let dirDevRec = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirDevRec) }
            let drClock = FakeMetricsClock(now: start, monotonicSeconds: 3000, timeZone: utc)
            let drStore = MetricsStore(baseDirectory: dirDevRec)
            let drAddr = "AA:BB:CC:DD:EE:36"
            let drID = try drStore.deviceID(forRawAddress: drAddr)
            try drStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: drID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
            ]))
            try drStore.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            ]), deviceID: drID)
            try drStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: start)), deviceID: drID)

            let drAudio = FakeCoreAudioBackend()
            let drMetrics = ListeningMetrics(store: drStore, clock: drClock, audioBackend: drAudio, saveDebounceDelay: .milliseconds(5), retentionSweepInterval: .zero)
            drMetrics.connect(address: drAddr)

            let devDirURL = drStore.historyURL(for: drID).deletingLastPathComponent()
            let stashedDirURL = dirDevRec.appendingPathComponent("stashed-dev-dir", isDirectory: true)
            let decoyTargetURL = dirDevRec.appendingPathComponent("decoy-dev-target", isDirectory: true)
            try FileManager.default.createDirectory(at: decoyTargetURL, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: devDirURL, to: stashedDirURL)
            try FileManager.default.createSymbolicLink(at: devDirURL, withDestinationURL: decoyTargetURL)

            var devRecoveryRan = false
            drStore.beforeSweepPublishHook = {
                devRecoveryRan = true
                // Restore original device directory (same inode) and explicitly clear BOTH device files!
                try? FileManager.default.removeItem(at: devDirURL)
                try? FileManager.default.moveItem(at: stashedDirURL, to: devDirURL)
                drMetrics.clearHistory(for: drID)
                drMetrics.clearBattery(for: drID)
            }
            await drMetrics.enforceRetentionNow()
            drStore.beforeSweepPublishHook = nil
            #expect(devRecoveryRan)
            #expect(drStore.lastError == nil)
            #expect(drMetrics.storageError == nil)
            #expect(drStore.protectionError(for: .history(deviceID: drID)) == nil)
            #expect(drStore.protectionError(for: .battery(deviceID: drID)) == nil)

            drClock.advanceBoth(seconds: 60)
            drMetrics.sampleBattery(Battery(percent: 49, charging: false))
            drMetrics.stop()
            #expect(drStore.lastError == nil)
            #expect(drMetrics.storageError == nil)
            #expect(try MetricsStore(baseDirectory: dirDevRec).loadBattery(deviceID: drID).lastReading?.percent == 49)
        }

        // 2) Replace entire `devices/` subtree with a symlink -> restore original `devices/` and clear all affected files
        //    inside `beforeSweepPublishHook` -> stale subtree error filtered, while unresolved/partial clear stays surfaced!
        do {
            let dirSub = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirSub) }
            let subClock = FakeMetricsClock(now: start, monotonicSeconds: 3200, timeZone: utc)
            let subStore = MetricsStore(baseDirectory: dirSub)
            let subAddr = "AA:BB:CC:DD:EE:37"
            let subID = try subStore.deviceID(forRawAddress: subAddr)
            try subStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: subID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: start, lastSeenAt: start)
            ]))
            try subStore.saveHistory(HistoryStoreFile(buckets: [
                HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
            ]), deviceID: subID)
            try subStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: start)), deviceID: subID)

            let subMetrics = ListeningMetrics(store: subStore, clock: subClock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .milliseconds(5), retentionSweepInterval: .zero)
            subMetrics.connect(address: subAddr)

            let devicesRootURL = dirSub.appendingPathComponent("devices", isDirectory: true)
            let stashedRootURL = dirSub.appendingPathComponent("stashed-devices-root", isDirectory: true)
            let decoyRootURL = dirSub.appendingPathComponent("decoy-devices-root", isDirectory: true)
            try FileManager.default.createDirectory(at: decoyRootURL, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: devicesRootURL, to: stashedRootURL)
            try FileManager.default.createSymbolicLink(at: devicesRootURL, withDestinationURL: decoyRootURL)

            var subtreeRecoveryRan = false
            subStore.beforeSweepPublishHook = {
                subtreeRecoveryRan = true
                try? FileManager.default.removeItem(at: devicesRootURL)
                try? FileManager.default.moveItem(at: stashedRootURL, to: devicesRootURL)
                subMetrics.clearHistory(for: subID)
                subMetrics.clearBattery(for: subID)
            }
            await subMetrics.enforceRetentionNow()
            subStore.beforeSweepPublishHook = nil
            #expect(subtreeRecoveryRan)
            #expect(subStore.lastError == nil)
            #expect(subMetrics.storageError == nil)
            #expect(subStore.protectionError(for: .history(deviceID: subID)) == nil)
            #expect(subStore.protectionError(for: .battery(deviceID: subID)) == nil)

            subClock.advanceBoth(seconds: 60)
            subMetrics.sampleBattery(Battery(percent: 47, charging: false))
            subMetrics.stop()
            #expect(try MetricsStore(baseDirectory: dirSub).loadBattery(deviceID: subID).lastReading?.percent == 47)

            // Unresolved `devices/` symlink with zero trusted device files MUST still surface subtree error!
            let dirUnres = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirUnres) }
            let unresDecoy = dirUnres.appendingPathComponent("decoy-unres", isDirectory: true)
            try FileManager.default.createDirectory(at: unresDecoy, withIntermediateDirectories: true)
            let unresStore = MetricsStore(baseDirectory: dirUnres)
            try unresStore.saveIndex(MetricsIndexFile())
            try FileManager.default.createSymbolicLink(at: dirUnres.appendingPathComponent("devices"), withDestinationURL: unresDecoy)
            let unresSweep = await unresStore.pruneFilesOnDisk(relativeTo: start, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!unresSweep.errors.isEmpty)
            #expect(unresStore.lastError != nil)
        }

        // Sweep directory privacy enforcement (A-S3-06): loose 0o755 dirs fail closed on chmod error and tighten to 0o700 on sweep mutation!
        let dirPerm = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dirPerm) }
        let permStore = MetricsStore(baseDirectory: dirPerm)
        try permStore.saveBattery(BatteryStoreFile(segments: [expiring], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: start.addingTimeInterval(86_400))), deviceID: id)
        let origBatPerm = try Data(contentsOf: permStore.batteryURL(for: id))
        let devDirPerm = permStore.batteryURL(for: id).deletingLastPathComponent()
        let devicesDirPerm = devDirPerm.deletingLastPathComponent()
        chmod(dirPerm.path, 0o755)
        chmod(devicesDirPerm.path, 0o755)
        chmod(devDirPerm.path, 0o755)

        permStore.failNextChmod = true
        let failedSweep = await permStore.pruneFilesOnDisk(relativeTo: start.addingTimeInterval(86_400), calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(!failedSweep.errors.isEmpty)
        #expect(try Data(contentsOf: permStore.batteryURL(for: id)) == origBatPerm)
        #expect(permStore.protectionError(for: .battery(deviceID: id)) == nil)

        let okSweep = await permStore.pruneFilesOnDisk(relativeTo: start.addingTimeInterval(86_400), calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(okSweep.errors.isEmpty)
        for p in [dirPerm.path, devicesDirPerm.path, devDirPerm.path] {
            var st = stat()
            #expect(stat(p, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o700)
        }
        #expect(try MetricsStore(baseDirectory: dirPerm).loadBattery(deviceID: id).segments.isEmpty)
    }

    // MARK: - 7. Deterministic Shutdown During Active In-Flight Persistence (A-S3-12)

    @Test("Shutdown during an actual in-flight Blood JSON encode and StoreIO write completes cleanly without deadlock or .tmp residue (A-S3-12)")
    func deterministicShutdownDuringActivePersistence() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 1000, timeZone: utc)
        let store = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .milliseconds(10))
        metrics.connect(address: "11:22:33:44:55:99")
        let id = try #require(metrics.connectedDeviceID)
        metrics.setBatteryEnabled(true, for: id)
        await metrics.waitForRetentionSweep()

        // Pause the REAL in-flight async write on StoreIO's serial queue right before atomic commit!
        let enteredIO = DispatchSemaphore(value: 0)
        let releaseIO = DispatchSemaphore(value: 0)
        let targetURL = store.batteryURL(for: id)
        let hooked = NSLock()
        nonisolated(unsafe) var didPause = false
        nonisolated(unsafe) var releaseSucceeded = false
        store.beforeCommitHook = { action in
            let url: URL
            switch action {
            case .create(let u), .replace(let u), .remove(let u): url = u
            }
            guard url == targetURL else { return }
            let shouldPause = hooked.withLock {
                if didPause { return false }
                didPause = true
                return true
            }
            if shouldPause {
                enteredIO.signal()
                let waitRes = releaseIO.wait(timeout: .now() + .seconds(5))
                hooked.withLock { releaseSucceeded = (waitRes == .success) }
            }
        }

        // First observation enters async write on StoreIO utility queue and pauses inside beforeCommitHook.
        metrics.sampleBattery(Battery(percent: 88, charging: false))
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredIO.wait(timeout: .now() + .seconds(2)) == .success)
            }
        }
        #expect(entered)

        // While first write is actively in-flight on StoreIO's utility queue, record a newer reading.
        // Release the paused I/O deterministically (zero timer/sleep) the exact instant `metrics.stop()` enters sync flush!
        clock.advanceBoth(seconds: 60)
        metrics.sampleBattery(Battery(percent: 84, charging: false))
        store.beforeSyncPersistHook = { url in
            if url == targetURL {
                releaseIO.signal()
            }
        }
        metrics.stop()
        #expect(hooked.withLock { releaseSucceeded })

        let persisted = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
        #expect(persisted.lastReading?.percent == 84)

        let enumerator = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil))
        let temps = enumerator.allObjects.compactMap { ($0 as? URL)?.lastPathComponent }.filter { $0.hasSuffix(".tmp") }
        #expect(temps.isEmpty)
    }

    // MARK: - 8. Missing Trusted Files & Ancestor Directories Fail Closed Across All Loads & Sweeps (A-S3-04, N-S3-02)

    @Test("External deletion of trusted index, history, battery, or device directory fails closed across reloads, sweeps, and re-created replacements (A-S3-04, N-S3-02)")
    func missingTrustedFilesAndDirectoriesFailClosed() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MetricsStore(baseDirectory: dir)
        let ts = Date(timeIntervalSince1970: 1_797_595_200)
        let id = "0123456789abcdef0123456789abcdef"
        try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: ts, lastSeenAt: ts)
        ]))
        let hb = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        try store.saveHistory(HistoryStoreFile(buckets: [hb]), deviceID: id)
        try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: ts)), deviceID: id)

        // Delete index.json externally -> reload MUST throw & protect
        try FileManager.default.removeItem(at: dir.appendingPathComponent("index.json"))
        #expect(throws: MetricsStoreError.self) { _ = try store.loadIndex() }
        #expect(store.protectionError(for: .index) != nil)

        // Delete entire devices/<id> directory -> reload of history & battery AND sweep MUST fail closed
        try FileManager.default.removeItem(at: dir.appendingPathComponent("devices/\(id)"))
        #expect(throws: MetricsStoreError.self) { _ = try store.loadHistory(deviceID: id) }
        #expect(throws: MetricsStoreError.self) { _ = try store.loadBattery(deviceID: id) }
        #expect(store.protectionError(for: .history(deviceID: id)) != nil)
        #expect(store.protectionError(for: .battery(deviceID: id)) != nil)

        // Separate store: delete devices/<id> BEFORE any reload, run sweep -> sweep MUST detect & protect!
        let dir2 = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let store2 = MetricsStore(baseDirectory: dir2)
        try store2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: ts)), deviceID: id)
        let origBytes = try Data(contentsOf: store2.batteryURL(for: id))
        try FileManager.default.removeItem(at: dir2.appendingPathComponent("devices/\(id)"))
        let sweep = await store2.pruneFilesOnDisk(relativeTo: ts, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(!sweep.errors.isEmpty)
        #expect(store2.protectionError(for: .battery(deviceID: id)) != nil)

        // Even if someone externally recreates the file before a pending flush, protection holds!
        try FileManager.default.createDirectory(at: dir2.appendingPathComponent("devices/\(id)"), withIntermediateDirectories: true)
        try origBytes.write(to: store2.batteryURL(for: id))
        #expect(throws: MetricsStoreError.self) {
            try store2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 50, charging: false, recordedAt: ts)), deviceID: id)
        }
        #expect(try Data(contentsOf: store2.batteryURL(for: id)) == origBytes)

        // Sweep checks trusted index.json both alone AND when the entire Metrics directory disappears (A-S3-04)!
        let dir3 = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir3) }
        let store3 = MetricsStore(baseDirectory: dir3)
        try store3.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: ts, lastSeenAt: ts)
        ]))
        try store3.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: ts)), deviceID: id)
        try FileManager.default.removeItem(at: dir3.appendingPathComponent("index.json"))
        let sweepIdxOnly = await store3.pruneFilesOnDisk(relativeTo: ts, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(!sweepIdxOnly.errors.isEmpty)
        #expect(store3.protectionError(for: .index) != nil)

        // Entire Metrics/ directory removed before sweep -> index, history, and battery ALL protected!
        let dir4 = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir4) }
        let store4 = MetricsStore(baseDirectory: dir4)
        try store4.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: ts, lastSeenAt: ts)
        ]))
        try store4.saveHistory(HistoryStoreFile(buckets: [hb]), deviceID: id)
        try store4.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: ts)), deviceID: id)
        try FileManager.default.removeItem(at: dir4)
        let sweepAllGone = await store4.pruneFilesOnDisk(relativeTo: ts, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(!sweepAllGone.errors.isEmpty)
        #expect(store4.protectionError(for: .index) != nil)
        #expect(store4.protectionError(for: .history(deviceID: id)) != nil)
        #expect(store4.protectionError(for: .battery(deviceID: id)) != nil)

        // Individual-file deletion + pending save + shutdown regression (A-S3-04):
        // Deleting trusted battery.json while a save is pending MUST fail closed at shutdown without recreating the file.
        let dir5 = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir5) }
        let clock5 = FakeMetricsClock(now: ts, monotonicSeconds: 1000)
        let store5 = MetricsStore(baseDirectory: dir5)
        let addr5 = "AA:BB:CC:DD:EE:44"
        let id5 = try store5.deviceID(forRawAddress: addr5)
        try store5.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id5, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: ts, lastSeenAt: ts)
        ]))
        try store5.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: ts)), deviceID: id5)
        let metrics5 = ListeningMetrics(store: store5, clock: clock5, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        await metrics5.waitForRetentionSweep()
        metrics5.connect(address: addr5)
        metrics5.sampleBattery(Battery(percent: 72, charging: false))
        try FileManager.default.removeItem(at: store5.batteryURL(for: id5))
        metrics5.stop()
        #expect(store5.protectionError(for: .battery(deviceID: id5)) != nil)
        #expect(!FileManager.default.fileExists(atPath: store5.batteryURL(for: id5).path))

        // Subtree-scoped directory integrity protection (A-S3-04):
        // Substituting ONLY `devices/` blocks device writes while a healthy `index.json` STILL persists opt-out changes!
        let dir6 = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir6) }
        let decoyDevices = dir6.appendingPathComponent("decoy-devices", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyDevices, withIntermediateDirectories: true)
        let store6 = MetricsStore(baseDirectory: dir6)
        let addr6 = "AA:BB:CC:DD:EE:22"
        let id6 = try store6.deviceID(forRawAddress: addr6)
        try store6.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id6, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: ts, lastSeenAt: ts)
        ]))
        try store6.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: ts)), deviceID: id6)
        let metrics6 = ListeningMetrics(store: store6, clock: FakeMetricsClock(now: ts), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
        metrics6.connect(address: addr6)
        // Swap ONLY `devices/` to a symlink!
        let devicesPath = dir6.appendingPathComponent("devices")
        try FileManager.default.removeItem(at: devicesPath)
        try FileManager.default.createSymbolicLink(at: devicesPath, withDestinationURL: decoyDevices)
        await metrics6.enforceRetentionNow()
        #expect(store6.protectionError(for: .battery(deviceID: id6)) != nil)
        #expect(store6.protectionError(for: .index) == nil)
        // Opt-out change on healthy index.json MUST still persist cleanly across reopening!
        metrics6.setBatteryEnabled(false, for: id6)
        metrics6.stop()
        let reopenedIdx = try MetricsStore(baseDirectory: dir6).loadIndex()
        #expect(reopenedIdx.devices.first(where: { $0.id == id6 })?.batteryEnabled == false)
    }

    // MARK: - 9. ReferenceDate ULP Retention Boundary Parity (A-S3-07, N-S3-01)

    @Test("History and battery retention preserve exact Foundation Date precision at boundary, nextUp, and nextDown (A-S3-07, N-S3-01)")
    func referenceDateRetentionPrecisionParity() async throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc

        // 2025-12-18 11:00Z ends at 2025-12-18 12:00:00Z (ref = 787_752_000.0, ulp = 2^-23; unix ulp = 2^-22).
        let bucket = HourBucket(key: HourBucketKey(year: 2025, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 600)
        let exactEnd = try #require(bucket.key.utcStartDate?.addingTimeInterval(3600))
        let justBefore = Date(timeIntervalSinceReferenceDate: exactEnd.timeIntervalSinceReferenceDate.nextDown)
        let justAfter = Date(timeIntervalSinceReferenceDate: exactEnd.timeIntervalSinceReferenceDate.nextUp)

        // Verify Foundation Date vs Blood filter & merge agree bit-for-bit on exact, nextDown, and nextUp!
        #expect(bucket.isValid(endingOnOrAfter: justBefore))
        #expect(bucket.isValid(endingOnOrAfter: exactEnd))
        #expect(!bucket.isValid(endingOnOrAfter: justAfter))

        #expect(try BloodMetricsBridge.filterValidHistoryChecked([bucket], cutoff: justBefore) == [bucket])
        #expect(try BloodMetricsBridge.filterValidHistoryChecked([bucket], cutoff: exactEnd) == [bucket])
        #expect(try BloodMetricsBridge.filterValidHistoryChecked([bucket], cutoff: justAfter).isEmpty)

        #expect(try BloodMetricsBridge.mergePruneHistoryChecked([bucket], cutoff: justBefore) == [bucket])
        #expect(try BloodMetricsBridge.mergePruneHistoryChecked([bucket], cutoff: exactEnd) == [bucket])
        #expect(try BloodMetricsBridge.mergePruneHistoryChecked([bucket], cutoff: justAfter).isEmpty)

        // End-to-end through MetricsStore.pruneHistoryBuckets, HistoryTracker.summary, and disk sweep!
        let nowExact = try #require(cal.date(byAdding: .month, value: 12, to: exactEnd))
        let nowJustAfter = Date(timeIntervalSinceReferenceDate: nowExact.timeIntervalSinceReferenceDate.nextUp)
        #expect(MetricsStore.pruneHistoryBuckets([bucket], relativeTo: nowExact, calendar: cal) == [bucket])
        #expect(MetricsStore.pruneHistoryBuckets([bucket], relativeTo: nowJustAfter, calendar: cal).isEmpty)

        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        try store.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: "ulp-dev")
        let sweep = await store.pruneFilesOnDisk(relativeTo: nowJustAfter, calendar: cal, batteryRetentionDays: 30)
        #expect(sweep.errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.historyURL(for: "ulp-dev").path))

        // Battery segments vs BatteryReadingRecord boundary parity at exact, nextUp, nextDown
        let batNow = Date(timeIntervalSinceReferenceDate: 819_288_000.0)
        let batCutoff = batNow.addingTimeInterval(-30 * 86_400.0)
        let segExact = DischargeSegment(recordedAt: batCutoff, durationSeconds: 3600, dropPercent: 5)
        let segExpired = DischargeSegment(recordedAt: Date(timeIntervalSinceReferenceDate: batCutoff.timeIntervalSinceReferenceDate.nextDown), durationSeconds: 3600, dropPercent: 5)
        let segKept = DischargeSegment(recordedAt: Date(timeIntervalSinceReferenceDate: batCutoff.timeIntervalSinceReferenceDate.nextUp), durationSeconds: 3600, dropPercent: 5)

        let rExact = BatteryReadingRecord(percent: 60, charging: false, recordedAt: segExact.recordedAt)
        let rExpired = BatteryReadingRecord(percent: 60, charging: false, recordedAt: segExpired.recordedAt)
        let rKept = BatteryReadingRecord(percent: 60, charging: false, recordedAt: segKept.recordedAt)

        #expect(MetricsStore.pruneBatteryReading(rExact, retentionDays: 30, relativeTo: batNow) != nil)
        #expect(MetricsStore.pruneBatteryReading(rExpired, retentionDays: 30, relativeTo: batNow) == nil)
        #expect(MetricsStore.pruneBatteryReading(rKept, retentionDays: 30, relativeTo: batNow) != nil)

        let prunedSegs = try MetricsStore.pruneBatterySegmentsChecked([segExact, segExpired, segKept], retentionDays: 30, relativeTo: batNow)
        #expect(prunedSegs == [segExact, segKept])
    }

    // MARK: - 10. ABI Strictness: Shared Arrays, Out-of-Range Ints, Malformed Battery Tags/Bounds (A-S3-08)

    @Test("Shared CoW arrays, out-of-range integers, contradictory battery tags, wall-clock expiry, and UTC conversion trap fail closed (A-S3-08, A-S3-16, A-S3-17)")
    func abiValidationAndMalformedBatteryBounds() throws {
        defer { resetBridgeHooks() }

        // Identical Swift Array passed for years/months/days -> distinct stack buffers, zero alias trap!
        let same = [Int64](repeating: 7, count: 7)
        let cb = muffle_core_metrics_CHourBucket(year: 7, month: 7, day: 7, hour: 10, utc_offset: 0, seconds: 1200)
        let wr = BloodMetricsBridge.rollupWeekC([cb], years: same, months: same, days: same)
        #expect(wr.total == 1200)
        #expect(wr.days[0] == 1200)

        // Out-of-range config integers fail closed (nil instead of clamping)
        var badCfg = BatteryForecastConfig.default
        badCfg.targetEndpointPercent = Int.max
        #expect(BloodMetricsBridge.toCEvalConfigStrict(badCfg, hasPendingCheck: false) == nil)

        // Out-of-range calibration check bounds map to invalid sentinel (0, -1), never collapsing to valid Int32.max
        let hugeCheck = DischargeSegment(
            recordedAt: Date(), durationSeconds: 3600, dropPercent: 10,
            calibrationCheck: BatteryHeldOutRun(predictedLowHours: Int.max, predictedHighHours: Int.max - 1, actualHoursToEndpoint: 10)
        )
        let cSeg = BloodMetricsBridge.toCSegmentForEvaluation(hugeCheck)
        #expect(cSeg.check_low_hours == 0 && cSeg.check_high_hours == -1)

        // Unknown suppression code (99) and reversed bounds (low > high) fail closed without trapping ClosedRange!
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock)
        learner.record(BatteryObservation(percent: 65, charging: false))

        BloodMetricsBridge.evaluateBatteryHook = {
            muffle_core_metrics_CBatteryEvalResult(
                suppression_kind: 99, phase_kind: 3, phase_has_count: 0, phase_checking: 0,
                has_range: 1, is_calibrated: 1, is_fresh: 1, pad0: 0,
                phase_count: 0, completed_groups: 3, required_groups: 3,
                range_low: 20, range_high: 10, pad1: 0
            )
        }
        let unknownEval = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(unknownEval.rangeHours == nil && unknownEval.suppressionReason == .nonPositiveRate)
        #expect(unknownEval.phase == nil && !unknownEval.isFresh)

        BloodMetricsBridge.evaluateBatteryHook = {
            muffle_core_metrics_CBatteryEvalResult(
                suppression_kind: 0, phase_kind: 3, phase_has_count: 0, phase_checking: 0,
                has_range: 1, is_calibrated: 1, is_fresh: 1, pad0: 0,
                phase_count: 0, completed_groups: 3, required_groups: 3,
                range_low: 20, range_high: 10, pad1: 0
            )
        }
        let reversedEval = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(reversedEval.rangeHours == nil && reversedEval.suppressionReason == .nonPositiveRate)
        #expect(reversedEval.phase == nil && !reversedEval.isFresh)

        // Contradictory evaluation tags (e.g. phase_kind=3 complete with 0 runs, suppression_kind=12 calibrationPending,
        // is_calibrated=0, is_fresh=0, or forged range with 0 groups) AND oversized width bounds MUST fail closed (A-S3-08)!
        let forgedCalibratedNoRuns = muffle_core_metrics_CBatteryEvalResult(
            suppression_kind: 0, phase_kind: 3, phase_has_count: 0, phase_checking: 0,
            has_range: 1, is_calibrated: 1, is_fresh: 1, pad0: 0,
            phase_count: 0, completed_groups: 0, required_groups: 3,
            range_low: 10, range_high: 12, pad1: 0
        )
        let contradictoryCases: [muffle_core_metrics_CBatteryEvalResult] = [
            muffle_core_metrics_CBatteryEvalResult(
                suppression_kind: 12, phase_kind: 3, phase_has_count: 0, phase_checking: 0,
                has_range: 0, is_calibrated: 0, is_fresh: 0, pad0: 0,
                phase_count: 0, completed_groups: 3, required_groups: 3,
                range_low: 0, range_high: 0, pad1: 0
            ),
            muffle_core_metrics_CBatteryEvalResult(
                suppression_kind: 0, phase_kind: 3, phase_has_count: 0, phase_checking: 0,
                has_range: 1, is_calibrated: 1, is_fresh: 1, pad0: 0,
                phase_count: 0, completed_groups: 3, required_groups: 3,
                range_low: 2, range_high: 20, pad1: 0 // width 18 > 0.5 * midpoint 11
            ),
            forgedCalibratedNoRuns,
        ]
        for badEval in contradictoryCases {
            BloodMetricsBridge.evaluateBatteryHook = { badEval }
            let ev = learner.evaluate(enabled: true, paused: false, connected: true)
            #expect(ev.phase == nil && !ev.isFresh && ev.rangeHours == nil && ev.suppressionReason == .nonPositiveRate)
        }

        // Rechecking phase MUST NEVER publish a forecast range even if Blood returns suppression_kind=0 + has_range=1 (A-S3-08)!
        do {
            let recheckClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 2000)
            let failedRuns = (0..<5).map { i in
                DischargeSegment(
                    recordedAt: recheckClock.now.addingTimeInterval(-Double(5 - i) * 7200),
                    durationSeconds: 3600, dropPercent: 10,
                    calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 25.0)
                )
            }
            let recheckLearner = BatteryLearner(clock: recheckClock, initialFile: BatteryStoreFile(segments: failedRuns, lastReading: nil))
            #expect(recheckLearner.record(BatteryObservation(percent: 65, charging: false)))
            BloodMetricsBridge.evaluateBatteryHook = {
                muffle_core_metrics_CBatteryEvalResult(
                    suppression_kind: 0, phase_kind: 2, phase_has_count: 1, phase_checking: 0,
                    has_range: 1, is_calibrated: 0, is_fresh: 1, pad0: 0,
                    phase_count: 0, completed_groups: 5, required_groups: 3,
                    range_low: 10, range_high: 12, pad1: 0
                )
            }
            let recheckEval = recheckLearner.evaluate(enabled: true, paused: false, connected: true)
            #expect(recheckEval.rangeHours == nil && recheckEval.phase == nil && recheckEval.suppressionReason == .nonPositiveRate)
            resetBridgeHooks()
            // Clean Blood evaluation properly reports .rechecking with nil rangeHours!
            let cleanRecheck = recheckLearner.evaluate(enabled: true, paused: false, connected: true)
            #expect(cleanRecheck.rangeHours == nil && cleanRecheck.suppressionReason == .calibrationPending)
        }

        // Frozen predictions in BatteryLearner.record MUST enforce maxWidthToMidpointRatio and group bounds (A-S3-08)!
        do {
            let freezeClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 3000)
            let goodSegs = (0..<3).map { i in
                DischargeSegment(recordedAt: freezeClock.now.addingTimeInterval(-Double(3 - i) * 7200), durationSeconds: 3600, dropPercent: 10)
            }
            let freezeLearner = BatteryLearner(clock: freezeClock, initialFile: BatteryStoreFile(segments: goodSegs, lastReading: nil))
            // Inject overly wide frozen range (1...100, width 99 > 0.5 * 50.5) at checkStartRange (25%) -> MUST NOT freeze!
            BloodMetricsBridge.predictBatteryHook = {
                muffle_core_metrics_CBatteryPredResult(
                    has_range: 1, suppression_kind: 0, pad0: 0, pad1: 0,
                    completed_groups: 3, range_low: 1, range_high: 100
                )
            }
            #expect(freezeLearner.record(BatteryObservation(percent: 25, charging: false)))
            freezeClock.advanceBoth(seconds: 1800)
            #expect(freezeLearner.record(BatteryObservation(percent: 10, charging: false)))
            #expect(freezeLearner.segments.last?.calibrationCheck == nil)
            resetBridgeHooks()
        }

        // High-variation discharge rates (60, 60, 20 %/hr -> ratio 3.0 > maxRateVariationRatio 2.0) MUST reject
        // forged published ranges in BOTH evaluate() and record() frozen predictions (A-S3-08)!
        do {
            let varClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 4000)
            // 10% in 600s = 60%/hr; 10% in 600s = 60%/hr; 10% in 1800s = 20%/hr -> ratio = 3.0 > 2.0
            let highVarSegs = [
                DischargeSegment(recordedAt: varClock.now.addingTimeInterval(-7200), durationSeconds: 600, dropPercent: 10),
                DischargeSegment(recordedAt: varClock.now.addingTimeInterval(-5400), durationSeconds: 600, dropPercent: 10),
                DischargeSegment(recordedAt: varClock.now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 10),
            ]
            let varLearner = BatteryLearner(clock: varClock, initialFile: BatteryStoreFile(segments: highVarSegs, lastReading: nil))
            #expect(varLearner.record(BatteryObservation(percent: 65, charging: false)))

            // 1) Forged evaluate() with 3 groups and narrow range 10...12 MUST be rejected!
            BloodMetricsBridge.evaluateBatteryHook = {
                muffle_core_metrics_CBatteryEvalResult(
                    suppression_kind: 0, phase_kind: 1, phase_has_count: 1, phase_checking: 0,
                    has_range: 1, is_calibrated: 0, is_fresh: 1, pad0: 0,
                    phase_count: 0, completed_groups: 3, required_groups: 3,
                    range_low: 10, range_high: 12, pad1: 0
                )
            }
            let forgedVarEval = varLearner.evaluate(enabled: true, paused: false, connected: true)
            #expect(forgedVarEval.rangeHours == nil && forgedVarEval.phase == nil && forgedVarEval.suppressionReason == .nonPositiveRate)
            resetBridgeHooks()
            // Clean Blood evaluation properly suppresses with .highVariation!
            let cleanVarEval = varLearner.evaluate(enabled: true, paused: false, connected: true)
            #expect(cleanVarEval.rangeHours == nil && cleanVarEval.suppressionReason == .highVariation)

            // 2) Forged frozen prediction in record() on a FRESH 3-group learner (NO prior 65% anchor, so
            //    segments.count == 3 and completed_groups == 3 matches exactly; rejection is SOLELY via variation guard!)
            let freshVarClock = FakeMetricsClock(now: varClock.now, monotonicSeconds: 4500)
            let freshVarLearner = BatteryLearner(clock: freshVarClock, initialFile: BatteryStoreFile(segments: highVarSegs, lastReading: nil))
            BloodMetricsBridge.predictBatteryHook = {
                muffle_core_metrics_CBatteryPredResult(
                    has_range: 1, suppression_kind: 0, pad0: 0, pad1: 0,
                    completed_groups: 3, range_low: 10, range_high: 12
                )
            }
            #expect(freshVarLearner.record(BatteryObservation(percent: 25, charging: false)))
            #expect(freshVarLearner.segments.count == 3)
            freshVarClock.advanceBoth(seconds: 1800)
            #expect(freshVarLearner.record(BatteryObservation(percent: 10, charging: false)))
            #expect(freshVarLearner.segments.last?.calibrationCheck == nil)

            // Positive control: identical 3-group setup with low variation (10, 10, 10 %/hr -> ratio 1.0 <= 2.0)
            // and the EXACT SAME hook (`completed_groups: 3, range 10...12`) DOES freeze and record the check!
            let lowVarClock = FakeMetricsClock(now: varClock.now, monotonicSeconds: 4500)
            let lowVarSegs = [
                DischargeSegment(recordedAt: lowVarClock.now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10),
                DischargeSegment(recordedAt: lowVarClock.now.addingTimeInterval(-5400), durationSeconds: 3600, dropPercent: 10),
                DischargeSegment(recordedAt: lowVarClock.now.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 10),
            ]
            let lowVarLearner = BatteryLearner(clock: lowVarClock, initialFile: BatteryStoreFile(segments: lowVarSegs, lastReading: nil))
            #expect(lowVarLearner.record(BatteryObservation(percent: 25, charging: false)))
            #expect(lowVarLearner.segments.count == 3)
            lowVarClock.advanceBoth(seconds: 1800)
            #expect(lowVarLearner.record(BatteryObservation(percent: 10, charging: false)))
            #expect(lowVarLearner.segments.last?.calibrationCheck != nil)
            resetBridgeHooks()
        }

        // Forged calibration completion on a fresh 65% reading with 0 runs MUST NOT allow claimCalibrationNotice
        // to persist a false calibration receipt to index.json (A-S3-08)!
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let store = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:66"
        let id = try store.deviceID(forRawAddress: addr)
        try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
        ]))
        let idxBefore = try Data(contentsOf: dir.appendingPathComponent("index.json"))
        let m = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: FakeMetricsClock(now: now), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
        m.connect(address: addr)
        m.sampleBattery(Battery(percent: 65, charging: false))
        for badClaim in [contradictoryCases[0], forgedCalibratedNoRuns] {
            BloodMetricsBridge.evaluateBatteryHook = { badClaim }
            #expect(!m.claimCalibrationNotice(for: id))
            #expect(try Data(contentsOf: dir.appendingPathComponent("index.json")) == idxBefore)
        }
        m.stop()

        // Malformed index string span exceeding required_bytes (while <= allocated sBuf.count) MUST fail closed (A-S3-08)!
        BloodMetricsBridge.decodeIndexJSONHook = { rBuf, _ in
            rBuf[0] = muffle_core_metrics_CDeviceRecordMeta(
                history_enabled: 1, history_paused: 0, battery_enabled: 1, battery_paused: 0,
                notice_state: 0, pad0: 0, pad1: 0, pad2: 0,
                created_ref: 0, last_seen_ref: 0,
                id_offset: 0, id_len: 12, alias_offset: 0, alias_len: 4
            )
            return muffle_core_metrics_JsonCodecResult(
                status: 0, found_version: 1, count: 1, required_bytes: 4, next_alias_number: 2,
                last_percent: 0, has_last_reading: 0, last_charging: 0,
                pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
            )
        }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeIndexJSON(Data("{}".utf8), label: "index.json", supportedVersion: 1)
        }

        // Wall-clock-only expiry regression in BatteryLearner.record (A-S3-16), BOTH normal AND with injected prune failure!
        resetBridgeHooks()
        let wallClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 1000)
        let wallLearner = BatteryLearner(clock: wallClock)
        #expect(wallLearner.record(BatteryObservation(percent: 80, charging: false)))
        wallClock.now = wallClock.now.addingTimeInterval(35 * 86_400)
        wallClock.monotonicSeconds += 600
        #expect(wallLearner.record(BatteryObservation(percent: 70, charging: false)))
        #expect(wallLearner.exportFile().segments.isEmpty)
        #expect(wallLearner.exportFile().lastReading?.percent == 70)

        // Repeat 35-day jump with an existing segment AND injected Blood prune failure ->
        // expired anchor MUST still be cleared, step MUST abort cleanly, and existing segment MUST survive!
        let failClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 1000)
        let existingSeg = DischargeSegment(recordedAt: failClock.now.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 10)
        let failLearner = BatteryLearner(clock: failClock, initialFile: BatteryStoreFile(segments: [existingSeg], lastReading: nil))
        #expect(failLearner.record(BatteryObservation(percent: 80, charging: false)))
        #expect(failLearner.hasActiveRun)
        BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in throw BloodTrapError(code: 7, message: "prune trap") }
        failClock.now = failClock.now.addingTimeInterval(35 * 86_400)
        failClock.monotonicSeconds += 600
        #expect(!failLearner.record(BatteryObservation(percent: 70, charging: false)))
        #expect(!failLearner.hasActiveRun) // Anchor cleared independently despite segment prune failure!
        resetBridgeHooks()
        // Subsequent valid reading starts a clean new anchor with ZERO bridged segment from the expired anchor!
        #expect(failLearner.record(BatteryObservation(percent: 65, charging: false)))
        #expect(failLearner.exportFile().segments.isEmpty)

        // Mid-checkpoint UTC conversion trap preserves exact elapsed listening time (A-S3-17)!
        let histClock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 5000, timeZone: TimeZone(secondsFromGMT: 0)!)
        let histTracker = HistoryTracker(clock: histClock)
        #expect(histTracker.setOutputActive(true))
        histClock.advanceBoth(seconds: 1200)
        BloodMetricsBridge.hourUTCStartHook = { _, _, _, _, _ in throw BloodTrapError(code: 7, message: "utc trap") }
        let recorded = histTracker.checkpoint()
        resetBridgeHooks()
        #expect(recorded == 1200)
        #expect(histTracker.buckets.reduce(0.0) { $0 + $1.seconds } == 1200)
    }

    // MARK: - 11. JSON Duplicate Keys, Extreme Legacy Ints, Escaped Keys/Aliases, Edge Floats & Size Cap (A-S3-09)

    @Test("JSON codecs reject duplicate keys, preserve extreme legacy Int history for pruning, handle escaped keys/aliases and enforce size limit (A-S3-09)")
    func jsonHardeningDuplicatesExtremeIntsAndSizeCap() async throws {
        defer { resetBridgeHooks() }
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // A. Duplicate recognized keys rejected
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeHistoryJSON(Data(#"{"schemaVersion":1,"schemaVersion":1,"buckets":[]}"#.utf8), label: "history.json", supportedVersion: 1)
        }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeHistoryJSON(Data(#"{"schemaVersion":1,"buckets":[],"buckets":[]}"#.utf8), label: "history.json", supportedVersion: 1)
        }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeBatteryJSON(Data(#"{"schemaVersion":1,"segments":[],"lastReading":null,"lastReading":null}"#.utf8), label: "battery.json", supportedVersion: 1)
        }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeIndexJSON(Data(#"{"schemaVersion":1,"nextAliasNumber":1,"nextAliasNumber":2,"devices":[]}"#.utf8), label: "index.json", supportedVersion: 1)
        }

        // B. Escaped key ("schema\u0056ersion") decodes cleanly
        let escapedKey = Data(#"{"schema\u0056ersion":1,"buckets":[]}"#.utf8)
        let decodedEscaped = try BloodMetricsBridge.decodeHistoryJSON(escapedKey, label: "history.json", supportedVersion: 1)
        #expect(decodedEscaped.buckets.isEmpty)

        // C. Mixed valid + extreme Int64.min/Int64.max legacy history.json decodes via MetricsStore and prunes ONLY corrupt entry!
        let mixedLegacy = Data("""
        {"schemaVersion":1,"buckets":[
            {"key":{"year":2026,"month":12,"day":18,"hour":9,"utcOffsetSeconds":0},"seconds":1200},
            {"key":{"year":-9223372036854775808,"month":1,"day":1,"hour":0,"utcOffsetSeconds":9223372036854775807},"seconds":600}
        ]}
        """.utf8)
        let store = MetricsStore(baseDirectory: dir)
        let devDir = dir.appendingPathComponent("devices/legacy-int", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try mixedLegacy.write(to: devDir.appendingPathComponent("history.json"))
        let loaded = try store.loadHistory(deviceID: "legacy-int")
        #expect(loaded.buckets.count == 2)
        let sweep = await store.pruneFilesOnDisk(relativeTo: Date(timeIntervalSince1970: 1_797_595_200), calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(sweep.errors.isEmpty)
        let cleaned = try MetricsStore(baseDirectory: dir).loadHistory(deviceID: "legacy-int")
        #expect(cleaned.buckets.count == 1 && cleaned.buckets[0].seconds == 1200)

        // D. Escaped aliases + edge decimals (-0.0, 1e-7, 15.125) + optional nulls round-trip with Foundation
        let ts = Date(timeIntervalSince1970: 1_797_595_200)
        let idx = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
            MetricsDeviceRecord(
                id: "0123456789abcdef0123456789abcdef",
                alias: "Sahil's \"XM6\" \\ Café 🎧",
                historyEnabled: true, historyPaused: false,
                batteryEnabled: true, batteryPaused: false,
                calibrationNoticeShown: nil, createdAt: ts, lastSeenAt: ts
            )
        ])
        let idxBytes = try BloodMetricsBridge.encodeIndexJSON(idx, label: "index.json")
        #expect(try BloodMetricsBridge.decodeIndexJSON(idxBytes, label: "index.json", supportedVersion: 1) == idx)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        #expect(try dec.decode(MetricsIndexFile.self, from: idxBytes) == idx)

        let edgeBat = BatteryStoreFile(segments: [
            DischargeSegment(recordedAt: ts, durationSeconds: 1e-7, dropPercent: 1, calibrationCheck: BatteryHeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.125))
        ], lastReading: nil)
        let batBytes = try BloodMetricsBridge.encodeBatteryJSON(edgeBat, label: "battery.json")
        #expect(try dec.decode(BatteryStoreFile.self, from: batBytes) == edgeBat)

        // Non-finite floats rejected cleanly on encode
        let nanHist = HistoryStoreFile(buckets: [HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: .nan)])
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.encodeHistoryJSON(nanHist, label: "history.json")
        }

        // E. Storage size limit enforced on BOTH initial-buffer AND status==8 retry paths for ALL THREE encoders (A-S3-09)!
        let sampleHist = HistoryStoreFile(buckets: [HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 1200)])
        let histLen = try BloodMetricsBridge.encodeHistoryJSON(sampleHist, label: "history.json").count
        let batLen = batBytes.count
        let idxLen = idxBytes.count

        for forceRetryCap in [Int?.none, Int?.some(16)] {
            BloodMetricsBridge.encodeInitialCapacityOverride = forceRetryCap

            BloodMetricsBridge.maxJSONBytesOverride = histLen
            #expect(try BloodMetricsBridge.encodeHistoryJSON(sampleHist, label: "history.json").count == histLen)
            BloodMetricsBridge.maxJSONBytesOverride = histLen - 1
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeHistoryJSON(sampleHist, label: "history.json")
            }

            BloodMetricsBridge.maxJSONBytesOverride = batLen
            #expect(try BloodMetricsBridge.encodeBatteryJSON(edgeBat, label: "battery.json").count == batLen)
            BloodMetricsBridge.maxJSONBytesOverride = batLen - 1
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeBatteryJSON(edgeBat, label: "battery.json")
            }

            BloodMetricsBridge.maxJSONBytesOverride = idxLen
            #expect(try BloodMetricsBridge.encodeIndexJSON(idx, label: "index.json").count == idxLen)
            BloodMetricsBridge.maxJSONBytesOverride = idxLen - 1
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeIndexJSON(idx, label: "index.json")
            }
        }
    }

    // MARK: - 12. Frozen v0.2.2 + v0.3.0 Downgrade & Real Interrupted-Write Rehearsal (A-S3-13)

    @Test("Frozen v0.2.2 and v0.3.0 downgrade readers and real staged write interruptions preserve complete data and identity (A-S3-13, A-S3-20)")
    func frozenDowngradeAndRealInterruptedWriteRehearsal() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawAddress = "AA:BB:CC:11:22:33"
        let store = MetricsStore(baseDirectory: dir)
        let deviceID = try store.deviceID(forRawAddress: rawAddress)
        let saltBefore = try Data(contentsOf: dir.appendingPathComponent("salt.key"))

        // Seed real-shape v0.2.2 fixtures (index without calibrationNoticeShown, battery with calibrationCheck)
        let v022Index = Data("""
        {"devices":[{"alias":"WH-1000XM6","batteryEnabled":true,"batteryPaused":false,"createdAt":"2026-01-15T10:00:00Z","historyEnabled":true,"historyPaused":false,"id":"\(deviceID)","lastSeenAt":"2026-03-01T12:30:00Z"}],"nextAliasNumber":2,"schemaVersion":1}
        """.utf8)
        let v022Battery = Data("""
        {"lastReading":{"charging":false,"percent":74,"recordedAt":"2026-12-18T11:00:00Z"},"schemaVersion":1,"segments":[{"calibrationCheck":{"actualHoursToEndpoint":15.25,"predictedHighHours":17,"predictedLowHours":14},"dropPercent":10,"durationSeconds":10800,"recordedAt":"2026-12-17T10:00:00Z"}]}
        """.utf8)
        let v022History = Data("""
        {"buckets":[{"key":{"day":1,"hour":1,"month":11,"utcOffsetSeconds":-14400,"year":2026},"seconds":1800}],"schemaVersion":1}
        """.utf8)

        let devDir = dir.appendingPathComponent("devices/\(deviceID)", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)
        try v022Index.write(to: dir.appendingPathComponent("index.json"))
        try v022Battery.write(to: devDir.appendingPathComponent("battery.json"))
        try v022History.write(to: devDir.appendingPathComponent("history.json"))

        // 0.4.0 Blood reads v0.2.2 fixtures, updates index with v0.3.0 calibrationNoticeShown, and writes back
        var idx = try store.loadIndex()
        var bat = try store.loadBattery(deviceID: deviceID)
        let histV1 = try store.loadHistory(deviceID: deviceID)
        idx.devices[0].calibrationNoticeShown = true
        try store.saveIndex(idx)
        bat.segments.append(DischargeSegment(recordedAt: Date(timeIntervalSince1970: 1_797_595_200), durationSeconds: 11_400, dropPercent: 10))
        try store.saveBattery(bat, deviceID: deviceID)
        try store.saveHistory(histV1, deviceID: deviceID)

        // Authentic downgrade: decode ALL THREE files through BOTH frozen v0.2.2 AND frozen v0.3.0 decoders
        // and compare COMPLETE expected records field-for-field (A-S3-13)!
        let fDec = JSONDecoder(); fDec.dateDecodingStrategy = .iso8601
        let iso = ISO8601DateFormatter()
        let createdDate = try #require(iso.date(from: "2026-01-15T10:00:00Z"))
        let lastSeenDate = try #require(iso.date(from: "2026-03-01T12:30:00Z"))
        let seg1Date = try #require(iso.date(from: "2026-12-17T10:00:00Z"))
        let seg2Date = Date(timeIntervalSince1970: 1_797_595_200)
        let readDate = try #require(iso.date(from: "2026-12-18T11:00:00Z"))

        let expectedV022Idx = FrozenV022IndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            FrozenV022DeviceRecord(
                id: deviceID, alias: "WH-1000XM6",
                historyEnabled: true, historyPaused: false,
                batteryEnabled: true, batteryPaused: false,
                createdAt: createdDate, lastSeenAt: lastSeenDate
            )
        ])
        let expectedV030Idx = FrozenV030IndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            FrozenV030DeviceRecord(
                id: deviceID, alias: "WH-1000XM6",
                historyEnabled: true, historyPaused: false,
                batteryEnabled: true, batteryPaused: false,
                calibrationNoticeShown: true,
                createdAt: createdDate, lastSeenAt: lastSeenDate
            )
        ])
        let expectedBatV1Segs = [
            FrozenV022DischargeSegment(
                recordedAt: seg1Date, durationSeconds: 10_800, dropPercent: 10,
                calibrationCheck: FrozenV022HeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.25)
            ),
            FrozenV022DischargeSegment(recordedAt: seg2Date, durationSeconds: 11_400, dropPercent: 10, calibrationCheck: nil)
        ]
        let expectedReading = FrozenV022BatteryReading(percent: 74, charging: false, recordedAt: readDate)
        let expectedV022Bat = FrozenV022BatteryFile(schemaVersion: 1, segments: expectedBatV1Segs, lastReading: expectedReading)
        let expectedV030Bat = FrozenV030BatteryFile(schemaVersion: 1, segments: expectedBatV1Segs, lastReading: expectedReading)
        let expectedV1Buckets = [
            FrozenV022HourBucket(key: FrozenV022HourKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -14400), seconds: 1800)
        ]
        let expectedV022Hist = FrozenV022HistoryFile(schemaVersion: 1, buckets: expectedV1Buckets)
        let expectedV030Hist = FrozenV030HistoryFile(schemaVersion: 1, buckets: expectedV1Buckets)

        let idxData = try Data(contentsOf: dir.appendingPathComponent("index.json"))
        let batData = try Data(contentsOf: devDir.appendingPathComponent("battery.json"))
        let histData = try Data(contentsOf: devDir.appendingPathComponent("history.json"))

        #expect(try fDec.decode(FrozenV022IndexFile.self, from: idxData) == expectedV022Idx)
        #expect(try fDec.decode(FrozenV022BatteryFile.self, from: batData) == expectedV022Bat)
        #expect(try fDec.decode(FrozenV022HistoryFile.self, from: histData) == expectedV022Hist)
        #expect(try fDec.decode(FrozenV030IndexFile.self, from: idxData) == expectedV030Idx)
        #expect(try fDec.decode(FrozenV030BatteryFile.self, from: batData) == expectedV030Bat)
        #expect(try fDec.decode(FrozenV030HistoryFile.self, from: histData) == expectedV030Hist)

        // Real staged write interruptions across ALL THREE files (history.json, battery.json, index.json)
        // verified field-for-field through 0.4.0, frozen v0.3.0, and frozen v0.2.2 readers (A-S3-13)!
        let histV2 = HistoryStoreFile(buckets: histV1.buckets + [
            HourBucket(key: HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -18000), seconds: 1200)
        ])
        let expectedV2Buckets = expectedV1Buckets + [
            FrozenV022HourBucket(key: FrozenV022HourKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -18000), seconds: 1200)
        ]

        for (stage, expectNew) in [(StoreInterruptStage.beforeFsync, false), (.beforeCommit, false), (.afterSwapBeforeUnlink, true)] {
            store.interruptAtStage = stage
            #expect(throws: MetricsStoreError.self) { try store.saveHistory(histV2, deviceID: deviceID) }
            store.interruptAtStage = nil
            if stage == .beforeCommit {
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasPrefix(".history.json.") && $0.hasSuffix(".write.tmp") })
            }
            let raw = try Data(contentsOf: devDir.appendingPathComponent("history.json"))
            let wantBuckets = expectNew ? expectedV2Buckets : expectedV1Buckets
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: deviceID) == (expectNew ? histV2 : histV1))
            #expect(try fDec.decode(FrozenV022HistoryFile.self, from: raw) == FrozenV022HistoryFile(schemaVersion: 1, buckets: wantBuckets))
            #expect(try fDec.decode(FrozenV030HistoryFile.self, from: raw) == FrozenV030HistoryFile(schemaVersion: 1, buckets: wantBuckets))
        }

        // Battery staged interruptions (.beforeFsync, .beforeCommit, .afterSwapBeforeUnlink)
        var batV2 = bat
        batV2.lastReading = BatteryReadingRecord(percent: 62, charging: true, recordedAt: seg2Date)
        let expectedReadingV2 = FrozenV022BatteryReading(percent: 62, charging: true, recordedAt: seg2Date)
        for (stage, expectNew) in [(StoreInterruptStage.beforeFsync, false), (.beforeCommit, false), (.afterSwapBeforeUnlink, true)] {
            store.interruptAtStage = stage
            #expect(throws: MetricsStoreError.self) { try store.saveBattery(batV2, deviceID: deviceID) }
            store.interruptAtStage = nil
            if stage == .beforeCommit {
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasPrefix(".battery.json.") && $0.hasSuffix(".write.tmp") })
            }
            let raw = try Data(contentsOf: devDir.appendingPathComponent("battery.json"))
            let wantReading = expectNew ? expectedReadingV2 : expectedReading
            #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: deviceID) == (expectNew ? batV2 : bat))
            #expect(try fDec.decode(FrozenV022BatteryFile.self, from: raw) == FrozenV022BatteryFile(schemaVersion: 1, segments: expectedBatV1Segs, lastReading: wantReading))
            #expect(try fDec.decode(FrozenV030BatteryFile.self, from: raw) == FrozenV030BatteryFile(schemaVersion: 1, segments: expectedBatV1Segs, lastReading: wantReading))
        }

        // Index staged interruptions (.beforeFsync, .beforeCommit, .afterSwapBeforeUnlink)
        var idxV2 = idx
        idxV2.devices[0].historyPaused = true
        let expectedV022IdxV2 = FrozenV022IndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            FrozenV022DeviceRecord(
                id: deviceID, alias: "WH-1000XM6",
                historyEnabled: true, historyPaused: true,
                batteryEnabled: true, batteryPaused: false,
                createdAt: createdDate, lastSeenAt: lastSeenDate
            )
        ])
        let expectedV030IdxV2 = FrozenV030IndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            FrozenV030DeviceRecord(
                id: deviceID, alias: "WH-1000XM6",
                historyEnabled: true, historyPaused: true,
                batteryEnabled: true, batteryPaused: false,
                calibrationNoticeShown: true,
                createdAt: createdDate, lastSeenAt: lastSeenDate
            )
        ])
        for (stage, expectNew) in [(StoreInterruptStage.beforeFsync, false), (.beforeCommit, false), (.afterSwapBeforeUnlink, true)] {
            store.interruptAtStage = stage
            #expect(throws: MetricsStoreError.self) { try store.saveIndex(idxV2) }
            store.interruptAtStage = nil
            if stage == .beforeCommit {
                #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix(".index.json.") && $0.hasSuffix(".write.tmp") })
            }
            let raw = try Data(contentsOf: dir.appendingPathComponent("index.json"))
            #expect(try MetricsStore(baseDirectory: dir).loadIndex() == (expectNew ? idxV2 : idx))
            #expect(try fDec.decode(FrozenV022IndexFile.self, from: raw) == (expectNew ? expectedV022IdxV2 : expectedV022Idx))
            #expect(try fDec.decode(FrozenV030IndexFile.self, from: raw) == (expectNew ? expectedV030IdxV2 : expectedV030Idx))
        }

        // Leave an active `.beforeCommit` replacement `.write.tmp` on `battery.json` alongside `history.json`'s
        // `.swap.tmp` so reopen + sweep exercises BOTH replacement `.write.tmp` and `.swap.tmp` recovery together.
        store.interruptAtStage = .beforeCommit
        #expect(throws: MetricsStoreError.self) { try store.saveBattery(batV2, deviceID: deviceID) }
        store.interruptAtStage = nil

        // Identity preserved untouched throughout downgrade + interrupted writes
        #expect(try Data(contentsOf: dir.appendingPathComponent("salt.key")) == saltBefore)
        #expect(try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: rawAddress) == deviceID)

        // Interrupted staging cleanup recovery, unlink-failure surfacing, and conflict preservation (A-S3-19, A-S3-20, A-S3-42, A-S3-55):
        // 1. Verify content-addressed `.write.tmp` (beforeCommit) and `.swap.tmp` (afterSwapBeforeUnlink) exist.
        let devPreSweep = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
        let basePreSweep = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(devPreSweep.contains { $0.hasSuffix(".write.tmp") })
        #expect(devPreSweep.contains { $0.hasSuffix(".swap.tmp") })
        #expect(basePreSweep.contains { $0.hasSuffix(".swap.tmp") })

        // 2. Plant BOTH an ambiguous `.stage.tmp` conflict file AND an invalid-UUID forged `.owned.tmp` file:
        //    BOTH MUST survive retention AND explicit clear (never auto-deleted without valid UUID + SHA-256)!
        let conflictBytes = Data(#"{"buckets":[],"schemaVersion":1,"externalConflict":true}"#.utf8)
        let conflictFile = devDir.appendingPathComponent(".history.json.external-conflict.stage.tmp")
        try conflictBytes.write(to: conflictFile)
        chmod(conflictFile.path, 0o600)

        let forgedOwnedBytes = Data(#"{"buckets":[],"schemaVersion":1,"forgedOwned":true}"#.utf8)
        let forgedOwnedFile = devDir.appendingPathComponent(".history.json.not-a-uuid.owned.tmp")
        try forgedOwnedBytes.write(to: forgedOwnedFile)
        chmod(forgedOwnedFile.path, 0o600)

        // 3. Reopen and run retention sweep -> ALL verified content-addressed `.write.tmp` / `.swap.tmp` files
        //    are recovered and removed, canonical files stay intact, and conflict/forged files survive untouched!
        let sweepClock = FakeMetricsClock(now: seg2Date, monotonicSeconds: 1000, timeZone: TimeZone(secondsFromGMT: 0)!)
        let reopenedStore = MetricsStore(baseDirectory: dir)
        let reopenedMetrics = ListeningMetrics(store: reopenedStore, clock: sweepClock, audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
        await reopenedMetrics.enforceRetentionNow()
        #expect(reopenedMetrics.storageError == nil)

        let devPostSweep = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
        let basePostSweep = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!devPostSweep.contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".swap.tmp") })
        #expect(devPostSweep.filter { $0.hasSuffix(".owned.tmp") } == [forgedOwnedFile.lastPathComponent])
        #expect(!basePostSweep.contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") })
        #expect(try Data(contentsOf: conflictFile) == conflictBytes)
        #expect(try Data(contentsOf: forgedOwnedFile) == forgedOwnedBytes)
        #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: deviceID) == histV2)

        // 4. Surface cleanup unlink failure as non-fatal warning on a committed write (A-S3-20, A-S3-22, A-S3-42),
        //    keeping trust reconciled and recovering the content-addressed `.swap.tmp` on next sweep!
        reopenedStore.failNextCleanupUnlink = true
        try reopenedStore.saveHistory(histV1, deviceID: deviceID)
        #expect(reopenedStore.lastError != nil)
        #expect(reopenedStore.protectionError(for: .history(deviceID: deviceID)) == nil)
        let devAfterUnlinkFail = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
        #expect(devAfterUnlinkFail.contains { $0.hasPrefix(".history.json.") && $0.hasSuffix(".swap.tmp") })
        await reopenedMetrics.enforceRetentionNow()
        let devAfterRecover = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
        #expect(!devAfterRecover.contains { $0.hasSuffix(".swap.tmp") })
        #expect(devAfterRecover.filter { $0.hasSuffix(".owned.tmp") } == [forgedOwnedFile.lastPathComponent])
        #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: deviceID) == histV1)

        // 5. Interrupt again + explicit clear -> ZERO canonical or verified owned staging files remain in devDir;
        //    ambiguous `.stage.tmp` (including pre-fsync partial and conflict) and invalid-UUID forged file stay preserved!
        reopenedStore.interruptAtStage = .afterSwapBeforeUnlink
        #expect(throws: MetricsStoreError.self) { try reopenedStore.saveHistory(histV2, deviceID: deviceID) }
        #expect(throws: MetricsStoreError.self) { try reopenedStore.saveBattery(bat, deviceID: deviceID) }
        reopenedStore.interruptAtStage = nil
        reopenedMetrics.clearHistory(for: deviceID)
        reopenedMetrics.clearBattery(for: deviceID)
        reopenedMetrics.stop()
        let remainingDevEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
        #expect(!remainingDevEntries.contains("history.json"))
        #expect(!remainingDevEntries.contains("battery.json"))
        #expect(!remainingDevEntries.contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".swap.tmp") })
        #expect(remainingDevEntries.filter { $0.hasSuffix(".owned.tmp") } == [forgedOwnedFile.lastPathComponent])
        #expect(remainingDevEntries.contains(conflictFile.lastPathComponent))
        #expect(try Data(contentsOf: conflictFile) == conflictBytes)
        #expect(try Data(contentsOf: forgedOwnedFile) == forgedOwnedBytes)
    }

    // MARK: - 13. Shortcut Routing, Scene Planning Fault Injection, and Blood Policy Ownership (A-S3-03, A-S3-10, A-S3-11)

    @Test("Shortcut routing faults still restore owned Quick Listen holds and reject mismatched key-down routes with zero setters (A-S3-03)")
    func shortcutRoutingFaultInjection() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let headset = SampleHeadset(variant: "default")
        let transport = try #require(headset.coordinator)
        let send = try #require(transport.send)
        var setterCount = 0
        transport.send = { req, complete in
            if req.reply == nil { setterCount += 1 }
            send(req, complete)
        }
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true, markerDefaults: defaults)
        defer { controller.stop() }
        controller.overlay = false
        controller.start()
        model.connect()
        for _ in 0..<80 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        // A. Key-down route mismatch or trap -> ZERO unintended setters!
        let beforeBadDown = setterCount
        controller.shortcutRouter = { _ in throw BloodScenesBridgeError.trapOrEntryFailure(operation: "test") }
        controller.shortcut("noise.ambient", down: true)
        controller.shortcutRouter = { _ in .noiseMode(.off, title: "Noise control off") }
        controller.shortcut("noise.ambient", down: true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(setterCount == beforeBadDown)
        #expect(controller.quickSource == nil)

        // B. Start a real "listen" shortcut hold, confirm temporary Ambient 20 mode is reached, then inject
        // a routing TRAP on key-up -> independent Swift ownership MUST immediately restore .noiseCancelling!
        controller.shortcutRouter = nil
        controller.shortcut("listen", down: true)
        for _ in 0..<120 where !(controller.quickSource == .shortcut && model.state.noise?.mode == .ambient && model.state.noise?.ambientLevel == 20) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(controller.quickSource == .shortcut)
        try #require(model.state.noise?.mode == .ambient && model.state.noise?.ambientLevel == 20 && model.state.noise?.focusOnVoice == true)

        controller.shortcutRouter = { _ in throw BloodScenesBridgeError.trapOrEntryFailure(operation: "test") }
        controller.shortcut("listen", down: false)
        for _ in 0..<120 where controller.quickSource != nil || controller.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.quickSource == nil)
        #expect(model.state.noise?.mode == .noiseCancelling) // Restored!
        #expect(controller.issue != nil) // Planner failure surfaced as interruption warning!
        controller.dismissIssue()

        // C. Explicit wrong-route key-up (Blood routes "listen" key-up as .noiseMode(.off)) ->
        // confirm temporary Ambient 20 reached BEFORE key-up, then verify immediate restoration to .noiseCancelling!
        controller.shortcutRouter = nil
        controller.shortcut("listen", down: true)
        for _ in 0..<120 where !(controller.quickSource == .shortcut && model.state.noise?.mode == .ambient && model.state.noise?.ambientLevel == 20) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(controller.quickSource == .shortcut)
        try #require(model.state.noise?.mode == .ambient && model.state.noise?.ambientLevel == 20 && model.state.noise?.focusOnVoice == true)

        controller.shortcutRouter = { _ in .noiseMode(.off, title: "Noise control off") }
        controller.shortcut("listen", down: false)
        for _ in 0..<120 where controller.quickSource != nil || controller.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(controller.quickSource == nil)
        #expect(model.state.noise?.mode == .noiseCancelling)
        #expect(controller.issue != nil)
    }

    @Test("Scene planning and validation faults abort multi-setting and Unicode scenes with zero partial setters and zero app launches (A-S3-10, A-S3-11, A-S3-15)")
    func scenePlanningFaultsAndPolicyOwnership() async throws {
        defer { resetBridgeHooks() }

        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let libraryFile = dir.appendingPathComponent("Scenes-v1.json")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let headset = SampleHeadset(variant: "default")
        let transport = try #require(headset.coordinator)
        let send = try #require(transport.send)
        var setterCount = 0
        transport.send = { req, complete in
            if req.reply == nil { setterCount += 1 }
            send(req, complete)
        }
        let model = HeadsetModel(opener: { headset })
        // Non-sample mode with isolated shortcuts/library/metrics/defaults, a real signed SceneApplication,
        // and a counted launcher hook (zero live user files or global hotkeys touched)!
        let controller = SceneController(
            model: model,
            sample: false,
            shortcuts: ShortcutCenter(sample: true),
            markerDefaults: defaults,
            library: SceneLibrary(file: libraryFile),
            metrics: ListeningMetrics(sample: true)
        )
        defer { controller.stop() }
        var appLaunchCount = 0
        controller.applicationLauncher = { _, whileCurrent in
            if whileCurrent() { appLaunchCount += 1 }
        }
        controller.overlay = false
        controller.start()
        model.connect()
        for _ in 0..<80 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)

        let signedApp = try await SceneApplication.select(URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let multiScene = ListeningScene(
            name: "Full Café", glyph: .focus, pinned: false,
            mode: .ambient, level: 15, voice: true, preset: 0x30, dsee: false, application: signedApp
        )
        try #require(controller.save(controller.library.scenes + [multiScene]))

        let before = setterCount

        // 1. Plausible OPPOSITE Blood target values (wrong mode .off, wrong voice false, wrong level 5) ->
        // independent Swift reconciliation MUST reject BEFORE submitting any setter or launching any app (A-S3-10)!
        let badTargets: [muffle_core_scenes_CSceneTarget] = [
            muffle_core_scenes_CSceneTarget(has_noise: 0, mode: 0, voice: 0, level: 1),    // missing noise
            muffle_core_scenes_CSceneTarget(has_noise: 1, mode: 0, voice: 0, level: 15),   // wrong mode (.off vs .ambient)
            muffle_core_scenes_CSceneTarget(has_noise: 1, mode: 2, voice: 0, level: 15),   // wrong voice (false vs true)
            muffle_core_scenes_CSceneTarget(has_noise: 1, mode: 2, voice: 1, level: 5),    // wrong level (5 vs 15)
        ]
        for badTarget in badTargets {
            BloodScenesBridge.planTargetHook = { badTarget }
            controller.apply(multiScene)
            try await Task.sleep(for: .milliseconds(25))
            #expect(setterCount == before)
            #expect(appLaunchCount == 0)
            #expect(controller.issue != nil)
            controller.dismissIssue()
        }

        // 2. Plausible inconsistent Blood diff (omitting noise when mode differs, or wrong preset/dsee) + trap -> zero setters & zero launches!
        BloodScenesBridge.planTargetHook = nil
        BloodScenesBridge.planDiffHook = {
            muffle_core_scenes_CSceneDiff(send_noise: 0, noise_mode: 2, noise_voice: 1, noise_level: 15, send_preset: 1, preset: 0x30, send_dsee: 1, dsee: 0)
        }
        controller.apply(multiScene)
        try await Task.sleep(for: .milliseconds(25))
        #expect(setterCount == before)
        #expect(appLaunchCount == 0)
        #expect(controller.issue != nil)
        controller.dismissIssue()

        BloodScenesBridge.planDiffHook = { throw BloodScenesBridgeError.trapOrEntryFailure(operation: "test") }
        controller.apply(multiScene)
        try await Task.sleep(for: .milliseconds(25))
        #expect(setterCount == before)
        #expect(appLaunchCount == 0)
        #expect(controller.issue != nil)
        controller.dismissIssue()

        // 3. Validation trap on non-ASCII Unicode scene -> MUST fail closed (NOT fall back to Swift)!
        BloodScenesBridge.planDiffHook = nil
        BloodScenesBridge.validateSceneHook = { throw BloodScenesBridgeError.trapOrEntryFailure(operation: "test") }
        #expect(!multiScene.valid)
        controller.apply(multiScene)
        try await Task.sleep(for: .milliseconds(25))
        #expect(setterCount == before)
        #expect(appLaunchCount == 0)
        controller.dismissIssue()

        // 4. Clean run applies Scene AND reaches applicationLauncher exactly once!
        resetBridgeHooks()
        controller.apply(multiScene)
        for _ in 0..<120 where controller.busy || appLaunchCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(setterCount > before)
        #expect(appLaunchCount == 1)

        // 4b. Final launch guard independent Swift check (A-S3-10b):
        // Verify launcher is ACTUALLY entered exactly once, `whileCurrent()` is true on the initially matched state,
        // then inject false-positive Blood `matchesHook == 1` while DSEE changes -> `whileCurrent()` rejects launch (0 launches)
        // and the operation completes cleanly without timing out!
        let asciiScene = ListeningScene(
            name: "Focus ASCII", glyph: .focus, pinned: false,
            mode: .noiseCancelling, preset: 0x31, dsee: true, application: signedApp
        )
        try #require(controller.save(controller.library.scenes + [asciiScene]))
        var launcherEntries = 0
        var initialMatchBeforeMutation = false
        var matchAfterMutation = true
        var guardedLaunches = 0
        controller.applicationLauncher = { _, whileCurrent in
            launcherEntries += 1
            initialMatchBeforeMutation = whileCurrent()
            // Simulate headphone DSEE toggling off asynchronously while signed-app verification runs,
            // with Blood `matchesHook` falsely reporting `1` (matched)!
            headset.state.dsee = false
            headset.onStateChange?(headset.state)
            try #require(model.state.dsee == false)
            BloodScenesBridge.matchesHook = { 1 }
            let stillCurrent = whileCurrent()
            matchAfterMutation = stillCurrent
            if stillCurrent { guardedLaunches += 1 }
        }
        controller.apply(asciiScene)
        for _ in 0..<120 where controller.busy { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!controller.busy)
        #expect(launcherEntries == 1)
        #expect(initialMatchBeforeMutation == true)
        #expect(matchAfterMutation == false)
        #expect(guardedLaunches == 0)
        resetBridgeHooks()

        // 5. Verify production Blood policy helpers (A-S3-11): pinnedScenes, canPin, reordered, theme switch
        #expect(controller.library.pinnedScenes.count == 3)
        #expect(!controller.library.canPin())
        #expect(controller.library.canPin(excluding: controller.library.pinnedScenes[0].id))
        let reordered = try #require(controller.library.reordered(from: 0, by: 1))
        #expect(reordered[0].id == controller.library.scenes[1].id && reordered[1].id == controller.library.scenes[0].id)
        #expect(PanelTheme.crema.switched(optionDown: false) == .cremaDark)
        #expect(PanelTheme.crema.switched(optionDown: true) == .bloodMoon)
        #expect(PanelTheme.bloodMoon.switched(optionDown: true) == .crema)

        // 6. Startup.recover independent Swift safety backstop (A-S3-15):
        // Inject false `.clean` Blood decision against EACH recovery source -> MUST fail closed every time!
        BloodScenesBridge.planStartupRecoveryHook = { .clean }
        let recDir = dir.appendingPathComponent("StartupRecovery", isDirectory: true)
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        let prefsDir = recDir.appendingPathComponent("Prefs", isDirectory: true)
        try FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true)
        chmod(prefsDir.path, 0o700)
        let domain = "dev.sarzgit.muffle.test.\(UUID().uuidString)"
        let recDefaults = try #require(UserDefaults(suiteName: domain))
        defer { recDefaults.removePersistentDomain(forName: domain) }
        let markerFile = recDir.appendingPathComponent("interrupted")
        var confirmCalls = 0

        // (a) Unreadable preferences plist (corrupt bytes) + false .clean -> fails closed!
        let plistURL = prefsDir.appendingPathComponent("\(domain).plist")
        try Data("not-a-plist".utf8).write(to: plistURL)
        chmod(plistURL.path, 0o600)
        #expect(!Startup.recover(defaults: recDefaults, domain: domain, file: markerFile, preferences: prefsDir) { confirmCalls += 1; return true })

        // (b) On-disk preferences flag == true + false .clean -> fails closed!
        let flaggedPlist = try PropertyListSerialization.data(fromPropertyList: [Startup.warning: true], format: .binary, options: 0)
        try flaggedPlist.write(to: plistURL)
        chmod(plistURL.path, 0o600)
        #expect(!Startup.recover(defaults: recDefaults, domain: domain, file: markerFile, preferences: prefsDir) { confirmCalls += 1; return true })

        // (c) UserDefaults pending flag == true + false .clean -> fails closed!
        try FileManager.default.removeItem(at: plistURL)
        recDefaults.set(true, forKey: Startup.warning)
        #expect(!Startup.recover(defaults: recDefaults, domain: domain, file: markerFile, preferences: prefsDir) { confirmCalls += 1; return true })
        recDefaults.removeObject(forKey: Startup.warning)

        // (d) Interruption marker file present + false .clean -> fails closed!
        try Data("1".utf8).write(to: markerFile)
        #expect(!Startup.recover(defaults: recDefaults, domain: domain, file: markerFile, preferences: prefsDir) { confirmCalls += 1; return true })
        #expect(confirmCalls == 0)

        // (e) Clean inputs with no marker -> succeeds cleanly!
        try FileManager.default.removeItem(at: markerFile)
        #expect(Startup.recover(defaults: recDefaults, domain: domain, file: markerFile, preferences: prefsDir) { confirmCalls += 1; return true })
        #expect(confirmCalls == 0)
    }

    // MARK: - 14. claimCalibrationNotice Short-Circuit Without Disk I/O (N-S3-03)

    @Test("claimCalibrationNotice short-circuits after stop and for disconnected unloaded devices without disk I/O or storageError mutation (N-S3-03)")
    func claimCalibrationNoticeShortCircuitsWithoutDiskIO() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MetricsStore(baseDirectory: dir)
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let id1 = try store.deviceID(forRawAddress: "AA:BB:CC:DD:EE:87")
        let id2 = try store.deviceID(forRawAddress: "AA:BB:CC:DD:EE:88")
        try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
            MetricsDeviceRecord(id: id1, alias: "XM6-1", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now),
            MetricsDeviceRecord(id: id2, alias: "XM6-2", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
        ]))
        // Device 1 is clean and auto-selected at startup; Device 2 is unloaded with corrupt battery.json.
        // If claimCalibrationNotice touches disk for unloaded/disconnected/stopped id2, storageError becomes non-nil!
        let dev2Dir = dir.appendingPathComponent("devices/\(id2)", isDirectory: true)
        try FileManager.default.createDirectory(at: dev2Dir, withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: dev2Dir.appendingPathComponent("battery.json"))

        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: FakeMetricsClock(now: now),
            audioBackend: FakeCoreAudioBackend(),
            retentionSweepInterval: .zero
        )
        #expect(metrics.storageError == nil)

        // Disconnected unloaded device -> returns false, zero disk load, storageError remains nil!
        #expect(!metrics.claimCalibrationNotice(for: id2))
        #expect(metrics.storageError == nil)

        // Stopped instance -> returns false, zero disk load, storageError remains nil!
        metrics.stop()
        #expect(!metrics.claimCalibrationNotice(for: id2))
        #expect(!metrics.claimCalibrationNotice(for: id1))
        #expect(metrics.storageError == nil)
    }

    // MARK: - 15. DST Rollups, #34 1,000-Scene Validation, Genuine Multi-Scalar Graphemes & Unicode Case/NFC/NFD (A-S3-14, N-S3-05)

    @Test("DST rollups, 1,000-scene validation, real multi-scalar graphemes, and non-ASCII case/NFC/NFD equivalence match v0.3.0 (A-S3-14, N-S3-05)")
    func dstRollupsAndRealMultiScalarUnicodeScenesParity() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        let fallBackNow = Date(timeIntervalSince1970: 1_793_556_000)
        let bEDT = HourBucket(key: HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -14400), seconds: 2400)
        let bEST = HourBucket(key: HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -18000), seconds: 1800)
        let daySum = HistoryAggregator.summary(for: .day, buckets: [bEST, bEDT], now: fallBackNow, timeZone: ny)
        #expect(daySum.totalSeconds == 4200 && daySum.bars[0].seconds == 4200)

        let springNow = Date(timeIntervalSince1970: 1_772_985_600)
        let bPre = HourBucket(key: HourBucketKey(year: 2026, month: 3, day: 8, hour: 1, utcOffsetSeconds: -18000), seconds: 1500)
        let bPost = HourBucket(key: HourBucketKey(year: 2026, month: 3, day: 8, hour: 3, utcOffsetSeconds: -14400), seconds: 2100)
        let springDay = HistoryAggregator.summary(for: .day, buckets: [bPre, bPost], now: springNow, timeZone: ny)
        #expect(springDay.totalSeconds == 3600 && springDay.bars[0].seconds == 3600)

        // 1,000-scene library (#34)
        var lib: [ListeningScene] = []
        lib.reserveCapacity(1000)
        for i in 0..<1000 {
            lib.append(ListeningScene(name: "Scene \(i)", glyph: .coding, pinned: i < 3, mode: .noiseCancelling, preset: 0x31))
        }
        #expect(SceneLibrary.valid(lib))
        var fourPins = lib; fourPins[3].pinned = true; #expect(!SceneLibrary.valid(fourPins))
        var dupName = lib; dupName[999].name = "  scene 0  "; #expect(!SceneLibrary.valid(dupName))
        var dupID = lib; dupID[999].id = lib[0].id; #expect(!SceneLibrary.valid(dupID))

        // Genuine multi-scalar grapheme clusters (7 scalars per family emoji = 336 scalars, 48 Swift Characters!)
        // plus regional indicator flags (2 scalars each) and combining marks ("e\u{0301}", 2 scalars each).
        var dseeState = HeadsetState(); dseeState.dsee = true
        for grapheme in ["👨‍👩‍👧‍👦", "🇺🇸", "e\u{0301}"] {
            let exactly48 = String(repeating: grapheme, count: 48)
            let tooLong49 = exactly48 + grapheme
            let validScene = ListeningScene(name: exactly48, glyph: .music, dsee: true)
            let invalidScene = ListeningScene(name: tooLong49, glyph: .music, dsee: true)
            #expect(validScene.valid)
            #expect(validScene.matches(dseeState))
            #expect(SceneLibrary.valid([validScene]))
            #expect(!invalidScene.valid)
            #expect(!invalidScene.matches(dseeState))
            #expect(!SceneLibrary.valid([invalidScene]))
        }
        #expect(!ListeningScene(name: "Bad\u{2028}Line", glyph: .music, dsee: true).valid)

        // Non-ASCII case folding (Greek Omega) and NFC vs NFD canonical equivalence duplicates
        let omegaUpper = ListeningScene(name: "Ω", glyph: .focus, dsee: true)
        let omegaLower = ListeningScene(name: "ω", glyph: .music, dsee: false)
        #expect(!SceneLibrary.valid([omegaUpper, omegaLower]))

        let cafeNFC = ListeningScene(name: "Caf\u{00E9}", glyph: .focus, dsee: true)
        let cafeNFD = ListeningScene(name: "Cafe\u{0301}", glyph: .music, dsee: false)
        #expect(!SceneLibrary.valid([cafeNFC, cafeNFD]))
    }

    // MARK: - 16. Directory Move/Replace Race at Commit and Trust Advance (A-S3-18)

    @Test("Directory move and replacement inside beforeCommitHook fails closed for create, replace, and automatic remove (A-S3-18)")
    func directoryMoveReplaceAtCommitAndTrustAdvance() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let bucketV1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let bucketV2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 1200)
        let extSentinel = Data(#"{"buckets":[{"key":{"day":18,"hour":11,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":333}],"schemaVersion":1}"#.utf8)

        // A. Creation race: directory moved & replaced inside beforeCommitHook(.create)
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
            let movedDevDir = root.appendingPathComponent("moved-create-dev", isDirectory: true)
            let store = MetricsStore(baseDirectory: metricsDir)
            let id = "dev-create"
            let targetURL = store.historyURL(for: id)
            let canonicalDevDir = targetURL.deletingLastPathComponent()

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == targetURL else { return }
                try? FileManager.default.moveItem(at: canonicalDevDir, to: movedDevDir)
                try? FileManager.default.createDirectory(at: canonicalDevDir, withIntermediateDirectories: true)
                try? extSentinel.write(to: targetURL)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [bucketV1]), deviceID: id)
            }
            store.beforeCommitHook = nil
            // Moved directory must NOT have received history.json; canonical replacement keeps extSentinel untouched;
            // file is protected and trust did NOT advance (subsequent save fails closed without overwriting canonical)!
            #expect(!FileManager.default.fileExists(atPath: movedDevDir.appendingPathComponent("history.json").path))
            #expect(try Data(contentsOf: targetURL) == extSentinel)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [bucketV2]), deviceID: id)
            }
            #expect(try Data(contentsOf: targetURL) == extSentinel)
        }

        // B. Replacement race: directory moved & replaced inside beforeCommitHook(.replace)
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
            let movedDevDir = root.appendingPathComponent("moved-replace-dev", isDirectory: true)
            let store = MetricsStore(baseDirectory: metricsDir)
            let id = "dev-replace"
            let targetURL = store.historyURL(for: id)
            let canonicalDevDir = targetURL.deletingLastPathComponent()

            try store.saveHistory(HistoryStoreFile(buckets: [bucketV1]), deviceID: id)
            let originalBytes = try Data(contentsOf: targetURL)

            store.beforeCommitHook = { action in
                guard case .replace(let u) = action, u == targetURL else { return }
                try? FileManager.default.moveItem(at: canonicalDevDir, to: movedDevDir)
                try? FileManager.default.createDirectory(at: canonicalDevDir, withIntermediateDirectories: true)
                try? extSentinel.write(to: targetURL)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [bucketV2]), deviceID: id)
            }
            store.beforeCommitHook = nil
            // Moved directory still holds original v1 bytes; canonical directory holds extSentinel untouched;
            // file is protected and trust stays unchanged!
            #expect(try Data(contentsOf: movedDevDir.appendingPathComponent("history.json")) == originalBytes)
            #expect(try Data(contentsOf: targetURL) == extSentinel)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [bucketV2]), deviceID: id)
            }
            #expect(try Data(contentsOf: targetURL) == extSentinel)
        }

        // C. Automatic removal race: directory moved & replaced inside beforeCommitHook(.remove)
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
            let movedDevDir = root.appendingPathComponent("moved-remove-dev", isDirectory: true)
            let store = MetricsStore(baseDirectory: metricsDir)
            let id = "dev-remove"
            let targetURL = store.historyURL(for: id)
            let canonicalDevDir = targetURL.deletingLastPathComponent()

            try store.saveHistory(HistoryStoreFile(buckets: [bucketV1]), deviceID: id)
            let originalBytes = try Data(contentsOf: targetURL)

            store.beforeCommitHook = { action in
                guard case .remove(let u) = action, u == targetURL else { return }
                try? FileManager.default.moveItem(at: canonicalDevDir, to: movedDevDir)
                try? FileManager.default.createDirectory(at: canonicalDevDir, withIntermediateDirectories: true)
                try? extSentinel.write(to: targetURL)
            }
            let gen = store.currentGeneration(for: .history(deviceID: id))
            #expect(throws: MetricsStoreError.self) {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
            }
            store.beforeCommitHook = nil
            // Neither moved directory's original file nor canonical directory's external file was removed;
            // file is protected and trust stays unchanged!
            #expect(try Data(contentsOf: movedDevDir.appendingPathComponent("history.json")) == originalBytes)
            #expect(try Data(contentsOf: targetURL) == extSentinel)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [bucketV2]), deviceID: id)
            }
            #expect(try Data(contentsOf: targetURL) == extSentinel)
        }

        // D. Post-commit / pre-trust-advance directory replacement rolls back moved dir and refuses trust advance!
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
            let movedDevDir = root.appendingPathComponent("moved-postcommit-dev", isDirectory: true)
            let store = MetricsStore(baseDirectory: metricsDir)
            let id = "dev-post"
            let targetURL = store.batteryURL(for: id)
            let canonicalDevDir = targetURL.deletingLastPathComponent()

            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: id)
            let originalBytes = try Data(contentsOf: targetURL)

            store.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == targetURL else { return }
                try? FileManager.default.moveItem(at: canonicalDevDir, to: movedDevDir)
                try? FileManager.default.createDirectory(at: canonicalDevDir, withIntermediateDirectories: true)
                try? extSentinel.write(to: targetURL)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: now)), deviceID: id)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(try Data(contentsOf: movedDevDir.appendingPathComponent("battery.json")) == originalBytes)
            #expect(try Data(contentsOf: targetURL) == extSentinel)
            #expect(store.protectionError(for: .battery(deviceID: id)) != nil)
        }

        // E. Non-trailing-slash URL(fileURLWithPath:) baseDirectory works identically for salt, index, history, battery, and sweep
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let noSlashURL = URL(fileURLWithPath: root.appendingPathComponent("NoSlashMetrics").path)
            let store = MetricsStore(baseDirectory: noSlashURL)
            let devID = try store.deviceID(forRawAddress: "11:22:33:44:55:66")
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: devID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [bucketV1]), deviceID: devID)
            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: now)), deviceID: devID)
            let sweep = await store.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweep.errors.isEmpty)
        }
    }

    // MARK: - 17. Contradictory Successful WireResult Counts, Retry Consistency & Open-FD Cleanup Safety (A-S3-01b, A-S3-19)

    @Test("External writes through an already-open file descriptor during commit cleanup and post-commit cleanup warnings behave safely (A-S3-19, A-S3-20, A-S3-21, A-S3-22)")
    func openDescriptorExternalWriteDuringCleanupFailsClosed() async throws {
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 1200)
        let extBytes = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":888}],"schemaVersion":1}"#.utf8)

        let overwriteViaOpenFD: @Sendable (Int32, Data) -> Void = { fd, data in
            _ = ftruncate(fd, 0)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = pwrite(fd, base, raw.count, 0)
            }
            _ = fsync(fd)
        }

        // A. Replacement cleanup race: concurrent writer holds an already-open fd to the original inode
        //    (swapped into `stageName`), modifies its bytes inside `beforeTrustAdvanceHook` (directory unchanged!),
        //    -> MUST NOT unlink modified inode, MUST restore it to `history.json`, protect file, and refuse trust advance!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-openfd-replace"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)

            let openFD = open(url.path, O_RDWR)
            try #require(openFD >= 0)
            defer { close(openFD) }

            store.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == url else { return }
                overwriteViaOpenFD(openFD, extBytes)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(try Data(contentsOf: url) == extBytes)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            // Trust did NOT advance: subsequent save fails closed without touching modified external bytes!
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
            #expect(try Data(contentsOf: url) == extBytes)
        }

        // B. Automatic removal cleanup race: concurrent writer holds an already-open fd to `history.json`
        //    (moved to `stageName`), writes new bytes inside `beforeTrustAdvanceHook(.remove)` ->
        //    MUST restore modified inode back to `history.json`, protect file, and refuse trust advance!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-openfd-remove"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            let openFD = open(url.path, O_RDWR)
            try #require(openFD >= 0)
            defer { close(openFD) }

            store.beforeTrustAdvanceHook = { action in
                guard case .remove(let u) = action, u == url else { return }
                overwriteViaOpenFD(openFD, extBytes)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(try Data(contentsOf: url) == extBytes)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
            #expect(try Data(contentsOf: url) == extBytes)
        }

        // C. Failed cleanup leaves `.owned.tmp` behind -> existing open descriptor modifies `.owned.tmp` bytes ->
        //    reopen + retention sweep detects SHA-256 mismatch, preserves modified bytes as `.conflict.stage.tmp`
        //    (NEVER deletes!), protects file, and surfaces integrity error (A-S3-19, A-S3-20)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-openfd-owned"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            let openFD = open(url.path, O_RDWR)
            try #require(openFD >= 0)
            defer { close(openFD) }

            store.failNextCleanupUnlink = true
            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            #expect(store.lastError != nil)
            let swapFiles = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".swap.tmp") }
            #expect(swapFiles.count == 1)

            // Modify the leftover `.swap.tmp` inode through our already-open descriptor!
            overwriteViaOpenFD(openFD, extBytes)

            // Reopen fresh store + run retention sweep -> SHA-256 mismatch MUST preserve bytes as `.conflict.stage.tmp`!
            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
            let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postEntries.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") })
            let conflictFiles = postEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflictFiles.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflictFiles[0])) == extBytes)
            // Subsequent automatic write on reopened store MUST remain blocked by conflict protection!
            #expect(throws: Error.self) {
                try reopened.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            }
        }

        // C2. Modification AFTER final live/displaced check (at final cleanup boundary) during replacement,
        //     automatic removal, AND recovery sweep: held descriptor catches change BEFORE unlinkat,
        //     preserves modified bytes as `.conflict.stage.tmp`, protects file, and fails closed (A-S3-19)!
        do {
            // 1) Replacement: modify openFD inside `beforeFinalCleanupUnlinkHook` (after finalLive + owned rename)
            let dir1 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir1) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let store1 = MetricsStore(baseDirectory: dir1)
            let id1 = "dev-final-replace"
            try store1.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id1, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store1.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id1)
            let url1 = store1.historyURL(for: id1)
            let devDir1 = url1.deletingLastPathComponent()
            let openFD1 = open(url1.path, O_RDWR)
            try #require(openFD1 >= 0)
            defer { close(openFD1) }

            store1.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                if targetURL == url1 { overwriteViaOpenFD(openFD1, extBytes) }
            }
            #expect(throws: MetricsStoreError.self) {
                try store1.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id1)
            }
            store1.beforeFinalCleanupUnlinkHook = nil
            #expect(store1.protectionError(for: .history(deviceID: id1)) != nil)
            let entries1 = try FileManager.default.contentsOfDirectory(atPath: devDir1.path)
            #expect(!entries1.contains { $0.hasSuffix(".owned.tmp") })
            let conflicts1 = entries1.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts1.count == 1)
            #expect(try Data(contentsOf: devDir1.appendingPathComponent(conflicts1[0])) == extBytes)
            #expect(throws: MetricsStoreError.self) {
                try store1.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id1)
            }

            // 2) Automatic removal: modify openFD inside `beforeFinalCleanupUnlinkHook` right before unlink
            let dir2 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir2) }
            let store2 = MetricsStore(baseDirectory: dir2)
            let id2 = "dev-final-remove"
            try store2.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id2)
            let url2 = store2.historyURL(for: id2)
            let devDir2 = url2.deletingLastPathComponent()
            let openFD2 = open(url2.path, O_RDWR)
            try #require(openFD2 >= 0)
            defer { close(openFD2) }

            store2.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                if targetURL == url2 { overwriteViaOpenFD(openFD2, extBytes) }
            }
            let gen2 = store2.currentGeneration(for: .history(deviceID: id2))
            #expect(throws: MetricsStoreError.self) {
                try store2.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id2, generation: gen2, removeIfEmpty: true)
            }
            store2.beforeFinalCleanupUnlinkHook = nil
            #expect(store2.protectionError(for: .history(deviceID: id2)) != nil)
            let entries2 = try FileManager.default.contentsOfDirectory(atPath: devDir2.path)
            #expect(!entries2.contains { $0.hasSuffix(".owned.tmp") })
            let conflicts2 = entries2.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts2.count == 1)
            #expect(try Data(contentsOf: devDir2.appendingPathComponent(conflicts2[0])) == extBytes)

            // 3) Recovery sweep: leave valid `.owned.tmp`, reopen, modify openFD DURING recovery right before unlink
            let dir3 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir3) }
            let store3 = MetricsStore(baseDirectory: dir3)
            let id3 = "dev-final-recovery"
            try store3.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id3, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store3.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id3)
            let url3 = store3.historyURL(for: id3)
            let devDir3 = url3.deletingLastPathComponent()
            let openFD3 = open(url3.path, O_RDWR)
            try #require(openFD3 >= 0)
            defer { close(openFD3) }

            store3.failNextCleanupUnlink = true
            try store3.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id3)
            let reopened3 = MetricsStore(baseDirectory: dir3)
            reopened3.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                if targetURL == url3 { overwriteViaOpenFD(openFD3, extBytes) }
            }
            let sweep3 = await reopened3.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            reopened3.beforeFinalCleanupUnlinkHook = nil
            #expect(!sweep3.errors.isEmpty)
            #expect(reopened3.protectionError(for: .history(deviceID: id3)) != nil)
            let entries3 = try FileManager.default.contentsOfDirectory(atPath: devDir3.path)
            #expect(!entries3.contains { $0.hasSuffix(".owned.tmp") })
            let conflicts3 = entries3.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts3.count == 1)
            #expect(try Data(contentsOf: devDir3.appendingPathComponent(conflicts3[0])) == extBytes)
            #expect(throws: MetricsStoreError.self) {
                try reopened3.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id3)
            }

            // 4) Recovery directory substitution inside `beforeFinalCleanupUnlinkHook` fails closed without unlinking (N-S3-R8-02)!
            let dir4 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir4) }
            let store4 = MetricsStore(baseDirectory: dir4)
            let id4 = "dev-recovery-dirswap"
            try store4.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id4, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store4.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id4)
            store4.failNextCleanupUnlink = true
            try store4.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id4)
            let url4 = store4.historyURL(for: id4)
            let origDevDir4 = url4.deletingLastPathComponent()
            let movedDevDir4 = dir4.appendingPathComponent("moved-dev-dir4", isDirectory: true)
            let reopened4 = MetricsStore(baseDirectory: dir4)
            reopened4.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                guard targetURL == url4 else { return }
                try? FileManager.default.moveItem(at: origDevDir4, to: movedDevDir4)
                try? FileManager.default.createDirectory(at: origDevDir4, withIntermediateDirectories: true)
            }
            let sweep4 = await reopened4.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            reopened4.beforeFinalCleanupUnlinkHook = nil
            #expect(!sweep4.errors.isEmpty)
            #expect(reopened4.protectionError(for: .history(deviceID: id4)) != nil)
            // Staged `.swap.tmp` inside the moved-aside directory MUST NOT have been unlinked!
            #expect(try FileManager.default.contentsOfDirectory(atPath: movedDevDir4.path).contains { $0.hasSuffix(".swap.tmp") })

            // 5) Moved-directory salt staging recovery fails closed without unlinking inside moved directory (N-S3-R8-02)!
            let root5 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root5) }
            let metricsDir5 = root5.appendingPathComponent("Metrics", isDirectory: true)
            let movedMetrics5 = root5.appendingPathComponent("moved-salt-metrics", isDirectory: true)
            let store5 = MetricsStore(baseDirectory: metricsDir5)
            _ = try store5.deviceID(forRawAddress: "AA:BB:CC:DD:EE:55")
            let saltBytes = Data((0..<32).map { UInt8(($0 * 11 + 5) & 0xFF) })
            let saltDigestHex = SHA256.hash(data: saltBytes).map { String(format: "%02x", $0) }.joined()
            let saltStageName = ".salt.key.\(UUID().uuidString).\(saltDigestHex).write.tmp"
            let saltStageURL = metricsDir5.appendingPathComponent(saltStageName)
            try saltBytes.write(to: saltStageURL)
            chmod(saltStageURL.path, 0o600)
            let saltTargetURL = metricsDir5.appendingPathComponent("salt.key")
            let reopened5 = MetricsStore(baseDirectory: metricsDir5)
            reopened5.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                guard targetURL == saltTargetURL else { return }
                try? FileManager.default.moveItem(at: metricsDir5, to: movedMetrics5)
                try? FileManager.default.createDirectory(at: metricsDir5, withIntermediateDirectories: true)
            }
            let sweep5 = await reopened5.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            reopened5.beforeFinalCleanupUnlinkHook = nil
            #expect(!sweep5.errors.isEmpty)
            #expect(try Data(contentsOf: movedMetrics5.appendingPathComponent(saltStageName)) == saltBytes)
        }

        // C3. Post-hash name replacement (AFTER SHA-256 verification, immediately before unlinkat) across
        //     live replacement cleanup, rollback cleanup, AND recovery sweep NEVER unlinks the replacement (A-S3-19)!
        do {
            final class CapturedNameBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value: String?
                func set(_ name: String) { lock.withLock { value = name } }
                func get() -> String? { lock.withLock { value } }
            }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            // 1) Live replacement cleanup: replace `ownedName` with a new inode inside `afterFinalCleanupDigestHook`
            let dir1 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir1) }
            let store1 = MetricsStore(baseDirectory: dir1)
            let id1 = "dev-posthash-live"
            try store1.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id1)
            let url1 = store1.historyURL(for: id1)
            let devDir1 = url1.deletingLastPathComponent()
            let replacedName1 = CapturedNameBox()
            store1.afterFinalCleanupDigestHook = { targetURL, name in
                guard targetURL == url1 else { return }
                replacedName1.set(name)
                let targetPath = devDir1.appendingPathComponent(name)
                try? extBytes.write(to: targetPath, options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try store1.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id1)
            }
            store1.afterFinalCleanupDigestHook = nil
            #expect(store1.protectionError(for: .history(deviceID: id1)) != nil)
            let name1 = try #require(replacedName1.get())
            let entries1 = try FileManager.default.contentsOfDirectory(atPath: devDir1.path)
            #expect(!entries1.contains(name1))
            let conflicts1 = entries1.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts1.count == 1)
            #expect(try Data(contentsOf: devDir1.appendingPathComponent(conflicts1[0])) == extBytes)

            // 2) Rollback cleanup: replace rollback `tempName` with a new inode inside `afterFinalCleanupDigestHook`
            let dir2 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir2) }
            let store2 = MetricsStore(baseDirectory: dir2)
            let id2 = "dev-posthash-rollback"
            try store2.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id2)
            let url2 = store2.historyURL(for: id2)
            let devDir2 = url2.deletingLastPathComponent()
            let preExt = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":777}],"schemaVersion":1}"#.utf8)
            store2.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url2 {
                    try? preExt.write(to: u, options: .atomic)
                }
            }
            let replacedName2 = CapturedNameBox()
            store2.afterFinalCleanupDigestHook = { targetURL, name in
                guard targetURL == url2 else { return }
                replacedName2.set(name)
                try? extBytes.write(to: devDir2.appendingPathComponent(name), options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try store2.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id2)
            }
            store2.beforeCommitHook = nil
            store2.afterFinalCleanupDigestHook = nil
            #expect(store2.protectionError(for: .history(deviceID: id2)) != nil)
            #expect(try Data(contentsOf: url2) == preExt)
            let name2 = try #require(replacedName2.get())
            let entries2 = try FileManager.default.contentsOfDirectory(atPath: devDir2.path)
            #expect(!entries2.contains(name2))
            let conflicts2 = entries2.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts2.count == 1)
            #expect(try Data(contentsOf: devDir2.appendingPathComponent(conflicts2[0])) == extBytes)

            // 3) Recovery sweep cleanup: replace `.owned.tmp` with a new inode inside `afterFinalCleanupDigestHook`
            let dir3 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir3) }
            let store3 = MetricsStore(baseDirectory: dir3)
            let id3 = "dev-posthash-recovery"
            try store3.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id3, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store3.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id3)
            store3.failNextCleanupUnlink = true
            try store3.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id3)
            let url3 = store3.historyURL(for: id3)
            let devDir3 = url3.deletingLastPathComponent()
            let reopened3 = MetricsStore(baseDirectory: dir3)
            let replacedName3 = CapturedNameBox()
            reopened3.afterFinalCleanupDigestHook = { targetURL, name in
                guard targetURL == url3 else { return }
                replacedName3.set(name)
                try? extBytes.write(to: devDir3.appendingPathComponent(name), options: .atomic)
            }
            let sweep3 = await reopened3.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            reopened3.afterFinalCleanupDigestHook = nil
            #expect(!sweep3.errors.isEmpty)
            #expect(reopened3.protectionError(for: .history(deviceID: id3)) != nil)
            let name3 = try #require(replacedName3.get())
            let entries3 = try FileManager.default.contentsOfDirectory(atPath: devDir3.path)
            #expect(!entries3.contains(name3))
            let conflicts3 = entries3.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts3.count == 1)
            #expect(try Data(contentsOf: devDir3.appendingPathComponent(conflicts3[0])) == extBytes)

            // 4) Rollback same-length open-fd modification between initial read and final verification (A-S3-19)!
            let dir4 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir4) }
            let store4 = MetricsStore(baseDirectory: dir4)
            let id4 = "dev-rollback-samelen"
            try store4.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id4)
            let url4 = store4.historyURL(for: id4)
            let devDir4 = url4.deletingLastPathComponent()
            let preExt4 = Data(#"{"buckets":[{"key":{"day":18,"hour":15,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":777}],"schemaVersion":1}"#.utf8)
            final class FDBox: @unchecked Sendable {
                private let lock = NSLock()
                private var fd: Int32 = -1
                func set(_ v: Int32) { lock.withLock { fd = v } }
                func get() -> Int32 { lock.withLock { fd } }
                func closeIfOpen() {
                    let cur = lock.withLock { () -> Int32 in let x = fd; fd = -1; return x }
                    if cur >= 0 { close(cur) }
                }
            }
            let rollbackFD = FDBox()
            defer { rollbackFD.closeIfOpen() }
            let expectedMutatedBox = CapturedNameBox()
            store4.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url4 {
                    try? preExt4.write(to: u, options: .atomic)
                }
            }
            store4.beforePostRollbackReadHook = { tempURL in
                let fd = open(tempURL.path, O_RDWR)
                if fd >= 0 { rollbackFD.set(fd) }
            }
            store4.beforeFinalCleanupUnlinkHook = { targetURL, name in
                guard targetURL == url4 else { return }
                let fd = rollbackFD.get()
                guard fd >= 0 else { return }
                let curBytes = (try? Data(contentsOf: devDir4.appendingPathComponent(name))) ?? Data()
                guard !curBytes.isEmpty else { return }
                // Mutate the first '2' to '3' (or fallback byte flip) while preserving exact length through open fd!
                var mutated = curBytes
                if let idx = mutated.firstIndex(of: UInt8(ascii: "2")) {
                    mutated[idx] = UInt8(ascii: "3")
                } else {
                    mutated[0] = mutated[0] == UInt8(ascii: "{") ? UInt8(ascii: "[") : UInt8(ascii: "{")
                }
                #expect(mutated.count == curBytes.count)
                expectedMutatedBox.set(String(decoding: mutated, as: UTF8.self))
                overwriteViaOpenFD(fd, mutated)
            }
            #expect(throws: MetricsStoreError.self) {
                try store4.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id4)
            }
            store4.beforeCommitHook = nil
            store4.beforePostRollbackReadHook = nil
            store4.beforeFinalCleanupUnlinkHook = nil
            #expect(store4.protectionError(for: .history(deviceID: id4)) != nil)
            #expect(try Data(contentsOf: url4) == preExt4)
            let expectedMutated = try #require(expectedMutatedBox.get())
            let entries4 = try FileManager.default.contentsOfDirectory(atPath: devDir4.path)
            let conflicts4 = entries4.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts4.count == 1)
            #expect(try Data(contentsOf: devDir4.appendingPathComponent(conflicts4[0])) == Data(expectedMutated.utf8))
        }

        // C4. Failed replacement when canonical destination vanishes or becomes corrupt after swap MUST NOT
        //     lose the last good original copy during recovery sweep or reopen (A-S3-20)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            for invalidateMode in ["remove", "corrupt"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-failed-swap-\(invalidateMode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origBytes = try Data(contentsOf: url)

                store.beforeTrustAdvanceHook = { action in
                    guard case .replace(let u) = action, u == url else { return }
                    if invalidateMode == "remove" {
                        try? FileManager.default.removeItem(at: url)
                    } else {
                        try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                    }
                }
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }
                store.beforeTrustAdvanceHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                // Reopen + sweep: original bytes MUST survive intact in `.conflict.stage.tmp` (NEVER deleted)!
                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let entries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                let conflicts = entries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origBytes)
            }

            // Also test raw unsealed `.swap.tmp` surviving a crash when canonical disappeared -> recovery MUST
            // preserve `.swap.tmp` as `.conflict.stage.tmp` instead of unlinking the last surviving original!
            let dirRaw = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirRaw) }
            let rawStore = MetricsStore(baseDirectory: dirRaw)
            let rawID = "dev-raw-swap-orphan"
            try rawStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: rawID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try rawStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: rawID)
            let rawURL = rawStore.historyURL(for: rawID)
            let rawDevDir = rawURL.deletingLastPathComponent()
            let origRawBytes = try Data(contentsOf: rawURL)
            rawStore.failNextCleanupUnlink = true
            try rawStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: rawID)
            #expect(try FileManager.default.contentsOfDirectory(atPath: rawDevDir.path).contains { $0.hasSuffix(".swap.tmp") })
            // Delete canonical `history.json` externally, then reopen + sweep!
            try FileManager.default.removeItem(at: rawURL)
            let reopenedRaw = MetricsStore(baseDirectory: dirRaw)
            let rawSweep = await reopenedRaw.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!rawSweep.errors.isEmpty)
            #expect(reopenedRaw.protectionError(for: .history(deviceID: rawID)) != nil)
            let rawEntries = try FileManager.default.contentsOfDirectory(atPath: rawDevDir.path)
            let rawConflicts = rawEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(rawConflicts.count == 1)
            #expect(try Data(contentsOf: rawDevDir.appendingPathComponent(rawConflicts[0])) == origRawBytes)

            // Unrelated valid same-schema replacement on canonical `history.json` MUST NOT authorize
            // recovery deletion of `.swap.tmp` (A-S3-20)!
            let dirUnrel = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirUnrel) }
            let uStore = MetricsStore(baseDirectory: dirUnrel)
            let uID = "dev-swap-unrelated-valid"
            try uStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: uID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try uStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: uID)
            let uURL = uStore.historyURL(for: uID)
            let uDevDir = uURL.deletingLastPathComponent()
            let uOrigBytes = try Data(contentsOf: uURL)
            uStore.failNextCleanupUnlink = true
            try uStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: uID)
            // Replace canonical `history.json` externally with unrelated VALID same-schema JSON!
            try extBytes.write(to: uURL, options: .atomic)
            let reopenedU = MetricsStore(baseDirectory: dirUnrel)
            let uSweep = await reopenedU.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!uSweep.errors.isEmpty)
            #expect(reopenedU.protectionError(for: .history(deviceID: uID)) != nil)
            let uEntries = try FileManager.default.contentsOfDirectory(atPath: uDevDir.path)
            let uConflicts = uEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(uConflicts.count == 1)
            #expect(try Data(contentsOf: uDevDir.appendingPathComponent(uConflicts[0])) == uOrigBytes)
            #expect(try Data(contentsOf: uURL) == extBytes)

            // Canonical disappearance OR corruption INSIDE `afterFinalCleanupDigestHook` during `.swap.tmp`
            // recovery MUST preserve `.swap.tmp` as `.conflict.stage.tmp` instead of unlinking it (A-S3-20)!
            for hookMode in ["remove", "corrupt"] {
                let dirMid = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirMid) }
                let mStore = MetricsStore(baseDirectory: dirMid)
                let mID = "dev-swap-midrecovery-\(hookMode)"
                try mStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: mID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try mStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: mID)
                let mURL = mStore.historyURL(for: mID)
                let mDevDir = mURL.deletingLastPathComponent()
                let mOrigBytes = try Data(contentsOf: mURL)
                mStore.failNextCleanupUnlink = true
                try mStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: mID)

                let reopenedM = MetricsStore(baseDirectory: dirMid)
                reopenedM.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == mURL else { return }
                    if hookMode == "remove" {
                        try? FileManager.default.removeItem(at: mURL)
                    } else {
                        try? Data("{corrupt".utf8).write(to: mURL, options: .atomic)
                    }
                }
                let mSweep = await reopenedM.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                reopenedM.afterFinalCleanupDigestHook = nil
                #expect(!mSweep.errors.isEmpty)
                #expect(reopenedM.protectionError(for: .history(deviceID: mID)) != nil)
                let mEntries = try FileManager.default.contentsOfDirectory(atPath: mDevDir.path)
                let mConflicts = mEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(mConflicts.count == 1)
                #expect(try Data(contentsOf: mDevDir.appendingPathComponent(mConflicts[0])) == mOrigBytes)
            }

            // C4b. Repeat disappearance, corruption, AND unrelated-valid-replacement during BOTH subsequent
            //      saves (`saveHistory`) AND automatic removals (`removeIfEmpty: true`) when a prior `.swap.tmp`
            //      exists, verifying the surviving original A is preserved as `.conflict.stage.tmp` through reopen (A-S3-20)!
            let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1500)
            for opKind in ["subsequentSave", "autoRemove"] {
                for hookMode in ["remove", "corrupt", "unrelatedValid"] {
                    let dirSub = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dirSub) }
                    let sStore = MetricsStore(baseDirectory: dirSub)
                    let sID = "dev-swap-\(opKind)-\(hookMode)"
                    try sStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: sID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    try sStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: sID)
                    let sURL = sStore.historyURL(for: sID)
                    let sDevDir = sURL.deletingLastPathComponent()
                    let origA = try Data(contentsOf: sURL)

                    // Save B while `failNextCleanupUnlink` leaves A in `.swap.tmp(A, B)`
                    sStore.failNextCleanupUnlink = true
                    try sStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: sID)
                    #expect(try FileManager.default.contentsOfDirectory(atPath: sDevDir.path).contains { $0.hasSuffix(".swap.tmp") })

                    // Mutate/remove canonical B inside `afterFinalCleanupDigestHook` during swap resolution!
                    sStore.afterFinalCleanupDigestHook = { targetURL, _ in
                        guard targetURL == sURL else { return }
                        switch hookMode {
                        case "remove":
                            try? FileManager.default.removeItem(at: sURL)
                        case "corrupt":
                            try? Data("{corrupt".utf8).write(to: sURL, options: .atomic)
                        default:
                            try? extBytes.write(to: sURL, options: .atomic)
                        }
                    }
                    #expect(throws: MetricsStoreError.self) {
                        if opKind == "subsequentSave" {
                            try sStore.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: sID)
                        } else {
                            let gen = sStore.currentGeneration(for: .history(deviceID: sID))
                            try sStore.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: sID, generation: gen, removeIfEmpty: true)
                        }
                    }
                    sStore.afterFinalCleanupDigestHook = nil
                    #expect(sStore.protectionError(for: .history(deviceID: sID)) != nil)

                    // Original A MUST survive in `.conflict.stage.tmp` both immediately AND after reopen + sweep!
                    let reopenedSub = MetricsStore(baseDirectory: dirSub)
                    _ = await reopenedSub.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    let subEntries = try FileManager.default.contentsOfDirectory(atPath: sDevDir.path)
                    let subConflicts = subEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(subConflicts.count == 1)
                    #expect(try Data(contentsOf: sDevDir.appendingPathComponent(subConflicts[0])) == origA)
                    if hookMode == "unrelatedValid" {
                        #expect(try Data(contentsOf: sURL) == extBytes)
                    }
                }
            }

            // C4c. Transient unlink failure during subsequent save with a prior `.swap.tmp(A, B)` MUST
            //      abort BEFORE modifying canonical B and MUST NOT promote `.swap.tmp` to `.owned.tmp`,
            //      so if B later vanishes before reopen + sweep, original A is STILL preserved as conflict (A-S3-20)!
            do {
                let dirTrans = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirTrans) }
                let tStore = MetricsStore(baseDirectory: dirTrans)
                let tID = "dev-swap-transient-unlink"
                try tStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: tID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try tStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: tID)
                let tURL = tStore.historyURL(for: tID)
                let tDevDir = tURL.deletingLastPathComponent()
                let origA = try Data(contentsOf: tURL)
                tStore.failNextCleanupUnlink = true
                try tStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: tID)
                let bytesB = try Data(contentsOf: tURL)

                tStore.failNextCleanupUnlink = true
                #expect(throws: MetricsStoreError.self) {
                    try tStore.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: tID)
                }
                // Canonical B stayed untouched, zero `.owned.tmp` was created, and `.swap.tmp` remained intact!
                #expect(tStore.protectionError(for: .history(deviceID: tID)) == nil)
                #expect(try Data(contentsOf: tURL) == bytesB)
                let midEntries = try FileManager.default.contentsOfDirectory(atPath: tDevDir.path)
                #expect(midEntries.contains { $0.hasSuffix(".swap.tmp") })
                #expect(!midEntries.contains { $0.hasSuffix(".owned.tmp") })

                // Now delete canonical B externally and reopen + sweep -> original A MUST be preserved!
                try FileManager.default.removeItem(at: tURL)
                let reopenedT = MetricsStore(baseDirectory: dirTrans)
                let tSweep = await reopenedT.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(!tSweep.errors.isEmpty)
                let tConflicts = try FileManager.default.contentsOfDirectory(atPath: tDevDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(tConflicts.count == 1)
                #expect(try Data(contentsOf: tDevDir.appendingPathComponent(tConflicts[0])) == origA)
            }
        }

        // D. Failed rename to `.owned.tmp` reconciles canonical trust cleanly AND preserves durable
        //    content-addressed `.swap.tmp` / `.remove.tmp` evidence so reopen + sweep + explicit clear
        //    clean up all expired/superseded residue while preserving ambiguous conflicts (A-S3-20, A-S3-21)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let clock = FakeMetricsClock(now: now, monotonicSeconds: 6000, timeZone: utc)
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:21"
            let id = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: id)
            let devDir = store.batteryURL(for: id).deletingLastPathComponent()

            // Plant an ambiguous conflict `.stage.tmp` file to prove it stays preserved untouched!
            let ambiguousConflict = devDir.appendingPathComponent(".battery.json.external-conflict.stage.tmp")
            try extBytes.write(to: ambiguousConflict)

            // Inject cleanup-unlink failure during replacement write -> canonical commit succeeds, trust advances,
            // and replacement-specific `.swap.tmp(A, B)` residue is left behind (A-S3-20, A-S3-42)!
            store.failNextCleanupUnlink = true
            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: now)), deviceID: id)
            #expect(store.lastError != nil)
            #expect(store.protectionError(for: .battery(deviceID: id)) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") })

            // Subsequent pending save via ListeningMetrics + shutdown MUST succeed without misclassifying as external!
            let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60), retentionSweepInterval: .zero)
            metrics.connect(address: addr)
            clock.advanceBoth(seconds: 120)
            metrics.sampleBattery(Battery(percent: 69, charging: false))
            #expect(store.pendingSaveCount == 1)
            metrics.stop()
            #expect(store.protectionError(for: .battery(deviceID: id)) == nil)
            #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 69)

            // Reopen + retention sweep MUST recover and delete the content-addressed `.swap.tmp` residue!
            let sweepAfterReplace = await MetricsStore(baseDirectory: dir).pruneFilesOnDisk(
                relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30
            )
            #expect(sweepAfterReplace.errors.isEmpty)
            let postReplaceEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postReplaceEntries.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") })
            #expect(try Data(contentsOf: ambiguousConflict) == extBytes)

            // Also verify owned-rename failure during automatic removal leaves content-addressed `.remove.tmp`
            // AND reconciles `.absent` trust AND recovers cleanly via sweep AND via explicit clear!
            let store2 = MetricsStore(baseDirectory: dir)
            _ = try store2.loadBattery(deviceID: id)
            store2.failNextOwnedRename = true
            let gen = store2.currentGeneration(for: .battery(deviceID: id))
            try store2.persistBatterySync(BatteryStoreFile(segments: [], lastReading: nil), deviceID: id, generation: gen, removeIfEmpty: true)
            #expect(store2.lastError != nil)
            #expect(store2.protectionError(for: .battery(deviceID: id)) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".remove.tmp") })

            // Reopen + retention sweep MUST eliminate the expired `.remove.tmp` residue completely!
            let sweepAfterRemove = await MetricsStore(baseDirectory: dir).pruneFilesOnDisk(
                relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30
            )
            #expect(sweepAfterRemove.errors.isEmpty)
            let postRemoveEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postRemoveEntries.contains { $0.hasSuffix(".remove.tmp") || $0.hasSuffix(".owned.tmp") })
            #expect(try Data(contentsOf: ambiguousConflict) == extBytes)

            // Re-write, trigger `failNextOwnedRename` on automatic removal again, and prove explicit `clearBattery`
            // also removes the `.remove.tmp` residue cleanly while preserving ambiguous conflict!
            try store2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 64, charging: false, recordedAt: now)), deviceID: id)
            store2.failNextOwnedRename = true
            let gen2 = store2.currentGeneration(for: .battery(deviceID: id))
            try store2.persistBatterySync(BatteryStoreFile(segments: [], lastReading: nil), deviceID: id, generation: gen2, removeIfEmpty: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".remove.tmp") })
            try store2.clearBattery(deviceID: id)
            let postClearEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postClearEntries.contains { $0.hasSuffix(".remove.tmp") || $0.hasSuffix(".owned.tmp") })
            #expect(try Data(contentsOf: ambiguousConflict) == extBytes)
            try store2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 61, charging: false, recordedAt: now)), deviceID: id)
            #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 61)
        }

        // D2. Consecutive creation + replacement cleanup failures NEVER create hard-link alias pairs (st_nlink == 2)
        //     or permanently block recovery on reopen, sweep, clear, and subsequent saves (A-S3-24)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-no-hardlink-pair"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            // 1) Exclusive creation uses RENAME_EXCL -> zero leftover .write.tmp and st_nlink == 1!
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let histURL = store.historyURL(for: id)
            let devDir = histURL.deletingLastPathComponent()
            var createStat = stat()
            #expect(lstat(histURL.path, &createStat) == 0 && createStat.st_nlink == 1)
            #expect(!((try FileManager.default.contentsOfDirectory(atPath: devDir.path)).contains { $0.hasSuffix(".write.tmp") }))

            // 2) Sequential replacement cleanup unlink failures leave single-link `.swap.tmp` residue (st_nlink == 1,
            //    zero hard-link alias pairs) and recover cleanly on reopen + sweep (A-S3-24, A-S3-42)!
            let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 900)
            store.failNextCleanupUnlink = true
            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            let resid1 = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".swap.tmp") }
            #expect(resid1.count == 1)
            var swapStat1 = stat()
            #expect(lstat(devDir.appendingPathComponent(resid1[0]).path, &swapStat1) == 0 && swapStat1.st_nlink == 1)

            // Reopen -> sweep recovers cleanly with ZERO protection errors -> second replacement cleanup failure
            // + sweep + clear + subsequent save all succeed!
            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
            #expect(!((try FileManager.default.contentsOfDirectory(atPath: devDir.path)).contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".write.tmp") }))

            reopened.failNextCleanupUnlink = true
            try reopened.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: id)
            let resid2 = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".swap.tmp") }
            #expect(resid2.count == 1)
            var swapStat2 = stat()
            #expect(lstat(devDir.appendingPathComponent(resid2[0]).path, &swapStat2) == 0 && swapStat2.st_nlink == 1)

            let reopened2 = MetricsStore(baseDirectory: dir)
            let sweep2 = await reopened2.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweep2.errors.isEmpty)
            #expect(reopened2.protectionError(for: .history(deviceID: id)) == nil)
            #expect(!((try FileManager.default.contentsOfDirectory(atPath: devDir.path)).contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".write.tmp") }))
            try reopened2.clearHistory(deviceID: id)
            #expect(reopened2.protectionError(for: .history(deviceID: id)) == nil)
            try reopened2.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b1])
        }

        // D3. Committed explicit clear with transient staging cleanup failure MUST clear in-memory records
        //     for BOTH history and battery so post-clear observations NEVER resurrect pre-clear data (A-S3-23)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let clock = FakeMetricsClock(now: now, monotonicSeconds: 8000, timeZone: utc)
            let audio = FakeCoreAudioBackend()
            let seedStore = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:23"
            let id = try seedStore.deviceID(forRawAddress: addr)
            let oldBucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 17, hour: 8, utcOffsetSeconds: 0), seconds: 1200)
            let oldSeg = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
            try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try seedStore.saveHistory(HistoryStoreFile(buckets: [oldBucket]), deviceID: id)
            seedStore.failNextCleanupUnlink = true
            try seedStore.saveHistory(HistoryStoreFile(buckets: [oldBucket, b1]), deviceID: id)
            try seedStore.saveBattery(BatteryStoreFile(segments: [oldSeg], lastReading: BatteryReadingRecord(percent: 82, charging: false, recordedAt: now)), deviceID: id)
            seedStore.failNextCleanupUnlink = true
            try seedStore.saveBattery(BatteryStoreFile(segments: [oldSeg], lastReading: BatteryReadingRecord(percent: 78, charging: false, recordedAt: now)), deviceID: id)

            let liveStore = MetricsStore(baseDirectory: dir)
            let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: audio, saveDebounceDelay: .seconds(60), retentionSweepInterval: .zero)
            metrics.connect(address: addr)
            await metrics.waitForRetentionSweep()

            // Leave fresh verified .owned.tmp residue for both files right before clear, then fail cleanup unlink during clear!
            try liveStore.saveHistory(HistoryStoreFile(buckets: [oldBucket, b1]), deviceID: id)
            liveStore.failNextCleanupUnlink = true
            try liveStore.saveHistory(HistoryStoreFile(buckets: [oldBucket, b1]), deviceID: id)
            liveStore.failNextCleanupUnlink = true
            try liveStore.saveBattery(BatteryStoreFile(segments: [oldSeg], lastReading: BatteryReadingRecord(percent: 77, charging: false, recordedAt: now)), deviceID: id)

            // Activate listening interval so history clear also verifies re-anchoring without backfilling old seconds!
            let dashAddr = addr.replacingOccurrences(of: ":", with: "-")
            audio.devices = [
                CoreAudioDeviceInfo(id: 11, uid: "\(dashAddr):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
            ]
            audio.processes = [
                CoreAudioProcessOutputInfo(id: 110, isRunningOutput: true, outputDeviceIDs: [11])
            ]
            audio.trigger(selector: kAudioHardwarePropertyDevices)
            await settleMainActor()

            liveStore.failNextCleanupUnlink = true
            metrics.clearHistory(for: id)
            #expect(metrics.storageError != nil)
            #expect(liveStore.protectionError(for: .history(deviceID: id)) == nil)

            liveStore.failNextCleanupUnlink = true
            metrics.clearBattery(for: id)
            #expect(metrics.storageError != nil)
            #expect(liveStore.protectionError(for: .battery(deviceID: id)) == nil)

            // Advance 180s AFTER clear -> collect ONLY post-clear listening interval and post-clear battery reading!
            clock.advanceBoth(seconds: 180)
            _ = metrics.checkpointActiveHistory()
            metrics.sampleBattery(Battery(percent: 54, charging: false))
            metrics.stop()

            // Reopen fresh store: ONLY post-clear observations survive; ZERO oldBucket or oldSeg resurrected!
            let reopenedHist = try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id)
            #expect(!reopenedHist.buckets.contains { $0.key == oldBucket.key })
            #expect(!reopenedHist.buckets.contains { $0.key == b1.key })
            #expect(reopenedHist.buckets.count == 1)
            #expect(abs(reopenedHist.buckets[0].seconds - 180.0) <= 1.0)

            let reopenedBat = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
            #expect(reopenedBat.segments.isEmpty)
            #expect(reopenedBat.lastReading?.percent == 54)

            // Also verify that when `.owned.tmp` WAS modified externally via an open fd before explicit clear,
            // clear STILL deletes the canonical file and clears in-memory state (no resurrection!), while preserving
            // the modified bytes as `.conflict.stage.tmp` and re-arming genuine integrity protection!
            let dirC = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirC) }
            let cStore = MetricsStore(baseDirectory: dirC)
            let cID = try cStore.deviceID(forRawAddress: addr)
            try cStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: cID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try cStore.saveHistory(HistoryStoreFile(buckets: [oldBucket]), deviceID: cID)
            let cHistURL = cStore.historyURL(for: cID)
            let cDevDir = cHistURL.deletingLastPathComponent()
            let cFD = open(cHistURL.path, O_RDWR)
            try #require(cFD >= 0)
            defer { close(cFD) }
            cStore.failNextCleanupUnlink = true
            try cStore.saveHistory(HistoryStoreFile(buckets: [oldBucket, b1]), deviceID: cID)
            overwriteViaOpenFD(cFD, extBytes)

            let cMetrics = ListeningMetrics(store: cStore, clock: FakeMetricsClock(now: now, monotonicSeconds: 9000, timeZone: utc), audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60), retentionSweepInterval: .zero)
            cMetrics.connect(address: addr)
            cMetrics.clearHistory(for: cID)
            #expect(cMetrics.storageError != nil)
            #expect(cStore.protectionError(for: .history(deviceID: cID)) != nil)
            #expect(cMetrics.historySummary(for: .week, deviceID: cID).totalSeconds == 0)
            let cEntries = try FileManager.default.contentsOfDirectory(atPath: cDevDir.path)
            let cConflicts = cEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(cConflicts.count == 1)
            #expect(try Data(contentsOf: cDevDir.appendingPathComponent(cConflicts[0])) == extBytes)
            cMetrics.stop()
        }

        // E. Cleanup unlink failure after committing `calibrationNoticeShown = true` delivers notice EXACTLY ONCE
        //    across the failure AND reopen, while surfacing the cleanup warning and recovering `.owned.tmp` (A-S3-22)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let clock = FakeMetricsClock(now: now, monotonicSeconds: 7000, timeZone: utc)
            let seedStore = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:22"
            let id = try seedStore.deviceID(forRawAddress: addr)
            try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
            ]))
            let accurateRuns = (0..<5).map { i in
                DischargeSegment(
                    recordedAt: now.addingTimeInterval(-Double(5 - i) * 7200),
                    durationSeconds: 3600, dropPercent: 10,
                    calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
                )
            }
            try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)

            let liveStore = MetricsStore(baseDirectory: dir)
            let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 65, charging: false))

            // Inject cleanup unlink failure on index.json during claimCalibrationNotice!
            liveStore.failNextCleanupUnlink = true
            #expect(metrics.claimCalibrationNotice(for: id) == true) // Shown ONCE!
            #expect(metrics.storageError != nil) // Cleanup warning surfaced!
            #expect(metrics.claimCalibrationNotice(for: id) == false) // Never shown a second time in same session!
            #expect(try MetricsStore(baseDirectory: dir).loadIndex().devices.first(where: { $0.id == id })?.calibrationNoticeShown == true)
            metrics.stop()

            // Reopen fresh instance: receipt is already persisted -> claim returns false AND sweep cleans up `.owned.tmp`!
            let reopenedStore = MetricsStore(baseDirectory: dir)
            let reopened = ListeningMetrics(store: reopenedStore, clock: FakeMetricsClock(now: now.addingTimeInterval(60), monotonicSeconds: 7060, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            reopened.connect(address: addr)
            reopened.sampleBattery(Battery(percent: 64, charging: false))
            #expect(reopened.claimCalibrationNotice(for: id) == false)
            await reopened.enforceRetentionNow()
            let baseEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(!baseEntries.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") })
            reopened.stop()
        }

        // E2. Committed calibration receipt (`calibrationNoticeShown = true`) followed by an open-fd modification
        //     of the displaced index during final cleanup delivers notice EXACTLY ONCE across current session and
        //     reopen while preserving conflict protection and `.conflict.stage.tmp` (A-S3-27)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let clock = FakeMetricsClock(now: now, monotonicSeconds: 7500, timeZone: utc)
            let seedStore = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:27"
            let id = try seedStore.deviceID(forRawAddress: addr)
            try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
            ]))
            let accurateRuns = (0..<5).map { i in
                DischargeSegment(
                    recordedAt: now.addingTimeInterval(-Double(5 - i) * 7200),
                    durationSeconds: 3600, dropPercent: 10,
                    calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
                )
            }
            try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)

            let idxURL = dir.appendingPathComponent("index.json")

            let liveStore = MetricsStore(baseDirectory: dir)
            let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 65, charging: false))

            // Open the live index.json inode AFTER connect() so this fd targets the exact inode displaced by claimCalibrationNotice!
            let idxOpenFD = open(idxURL.path, O_RDWR)
            try #require(idxOpenFD >= 0)
            defer { close(idxOpenFD) }

            liveStore.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                if targetURL == idxURL { overwriteViaOpenFD(idxOpenFD, extBytes) }
            }
            #expect(metrics.claimCalibrationNotice(for: id) == true) // Delivered ONCE despite final staging conflict!
            liveStore.beforeFinalCleanupUnlinkHook = nil
            #expect(metrics.storageError != nil)
            #expect(liveStore.protectionError(for: .index) != nil) // Conflict protection preserved!
            #expect(metrics.claimCalibrationNotice(for: id) == false) // Never shown twice in same session!
            let baseEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            let idxConflicts = baseEntries.filter { $0.hasPrefix(".index.json.") && $0.hasSuffix(".conflict.stage.tmp") }
            #expect(idxConflicts.count == 1)
            #expect(try Data(contentsOf: dir.appendingPathComponent(idxConflicts[0])) == extBytes)
            #expect(try MetricsStore(baseDirectory: dir).loadIndex().devices.first(where: { $0.id == id })?.calibrationNoticeShown == true)
            metrics.stop()

            // Reopen fresh instance: receipt is already persisted -> claim returns false!
            let reopened = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: FakeMetricsClock(now: now.addingTimeInterval(60), monotonicSeconds: 7560, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            reopened.connect(address: addr)
            reopened.sampleBattery(Battery(percent: 64, charging: false))
            #expect(reopened.claimCalibrationNotice(for: id) == false)
            reopened.stop()

            // E2b. Displaced `.swap.tmp` disappears during `beforeTrustAdvanceHook` so rollback cannot undo
            //      the surviving canonical `index.json` receipt -> MUST still deliver notice EXACTLY ONCE
            //      across current session and reopen while keeping `.index` protected (A-S3-27)!
            let dirVanish = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirVanish) }
            let seedV = MetricsStore(baseDirectory: dirVanish)
            let addrV = "AA:BB:CC:DD:EE:28"
            let idV = try seedV.deviceID(forRawAddress: addrV)
            try seedV.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: idV, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
            ]))
            try seedV.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: idV)

            let liveV = MetricsStore(baseDirectory: dirVanish)
            let metricsV = ListeningMetrics(store: liveV, clock: FakeMetricsClock(now: now, monotonicSeconds: 7600, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            metricsV.connect(address: addrV)
            metricsV.sampleBattery(Battery(percent: 65, charging: false))
            let idxURLV = dirVanish.appendingPathComponent("index.json")
            liveV.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == idxURLV else { return }
                let items = (try? FileManager.default.contentsOfDirectory(atPath: dirVanish.path)) ?? []
                for item in items where item.hasPrefix(".index.json.") && item.hasSuffix(".swap.tmp") {
                    try? FileManager.default.removeItem(at: dirVanish.appendingPathComponent(item))
                }
            }
            #expect(metricsV.claimCalibrationNotice(for: idV) == true) // Delivered ONCE despite missing displaced swap!
            liveV.beforeTrustAdvanceHook = nil
            #expect(metricsV.storageError != nil)
            #expect(liveV.protectionError(for: .index) != nil)
            #expect(metricsV.claimCalibrationNotice(for: idV) == false) // Never shown twice!
            #expect(try MetricsStore(baseDirectory: dirVanish).loadIndex().devices.first(where: { $0.id == idV })?.calibrationNoticeShown == true)
            metricsV.stop()

            let reopenedV = ListeningMetrics(store: MetricsStore(baseDirectory: dirVanish), clock: FakeMetricsClock(now: now.addingTimeInterval(60), monotonicSeconds: 7660, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            reopenedV.connect(address: addrV)
            reopenedV.sampleBattery(Battery(percent: 64, charging: false))
            #expect(reopenedV.claimCalibrationNotice(for: idV) == false)
            reopenedV.stop()
        }

        // F. Pre-swap interruption between `rename(writeName -> swapName)` and `RENAME_SWAP`, followed immediately
        //    by explicit clear BEFORE the first sweep, cleans up `.swap.tmp` with ZERO false conflict or protection (A-S3-28, N-S3-R8-01)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-preswap-clear"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: id)
            let devDir = store.historyURL(for: id).deletingLastPathComponent()

            // Interrupt precisely between rename-to-swapName and RENAME_SWAP for BOTH history and battery!
            store.interruptAtStage = .beforeSwap
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 72, charging: false, recordedAt: now)), deviceID: id)
            }
            store.interruptAtStage = nil
            let preClearEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(preClearEntries.filter { $0.hasSuffix(".swap.tmp") }.count == 2)

            // Reopen WITHOUT running sweep first, and run explicit clear directly!
            let reopened = MetricsStore(baseDirectory: dir)
            let histWarn = try reopened.clearHistory(deviceID: id)
            let batWarn = try reopened.clearBattery(deviceID: id)
            #expect(histWarn == nil && batWarn == nil)
            #expect(reopened.lastError == nil)
            #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
            #expect(reopened.protectionError(for: .battery(deviceID: id)) == nil)
            let postClearEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postClearEntries.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") || $0.hasSuffix(".owned.tmp") })

            // Fresh post-clear writes succeed cleanly!
            try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            try reopened.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 61, charging: false, recordedAt: now)), deviceID: id)
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
            #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 61)

            // F2. Combine pre-swap interruption + explicit clear WITH `failNextCleanupUnlink`:
            //     because pre-swap `.swap.tmp` was durably promoted to `.owned.tmp` before canonical clear,
            //     subsequent reopen + sweep cleans it up with ZERO false conflict or protection (A-S3-28, N-S3-R8-01)!
            let dirF2 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirF2) }
            let storeF2 = MetricsStore(baseDirectory: dirF2)
            let idF2 = "dev-preswap-clear-unlinkfail"
            try storeF2.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: idF2, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try storeF2.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idF2)
            try storeF2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: idF2)
            let devDirF2 = storeF2.historyURL(for: idF2).deletingLastPathComponent()

            storeF2.interruptAtStage = .beforeSwap
            #expect(throws: MetricsStoreError.self) {
                try storeF2.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idF2)
            }
            #expect(throws: MetricsStoreError.self) {
                try storeF2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 72, charging: false, recordedAt: now)), deviceID: idF2)
            }
            storeF2.interruptAtStage = nil

            let clearStoreF2 = MetricsStore(baseDirectory: dirF2)
            clearStoreF2.failNextCleanupUnlink = true
            let wHist = try clearStoreF2.clearHistory(deviceID: idF2)
            clearStoreF2.failNextCleanupUnlink = true
            let wBat = try clearStoreF2.clearBattery(deviceID: idF2)
            #expect(wHist != nil && wBat != nil) // Non-fatal cleanup warnings only
            #expect(clearStoreF2.protectionError(for: .history(deviceID: idF2)) == nil)
            #expect(clearStoreF2.protectionError(for: .battery(deviceID: idF2)) == nil)
            let midEntriesF2 = try FileManager.default.contentsOfDirectory(atPath: devDirF2.path)
            let midOwnedF2 = midEntriesF2.filter { $0.hasSuffix(".owned.tmp") }
            #expect(midOwnedF2.count == 2)
            #expect(midOwnedF2.allSatisfy { $0.contains(".s") })
            #expect(!midEntriesF2.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })

            let sweepStoreF2 = MetricsStore(baseDirectory: dirF2)
            let sweepF2 = await sweepStoreF2.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweepF2.errors.isEmpty)
            #expect(sweepStoreF2.protectionError(for: .history(deviceID: idF2)) == nil)
            #expect(sweepStoreF2.protectionError(for: .battery(deviceID: idF2)) == nil)
            let postEntriesF2 = try FileManager.default.contentsOfDirectory(atPath: devDirF2.path)
            #expect(!postEntriesF2.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".conflict.stage.tmp") })

            try sweepStoreF2.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idF2)
            try sweepStoreF2.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 58, charging: false, recordedAt: now)), deviceID: idF2)
            #expect(try MetricsStore(baseDirectory: dirF2).loadHistory(deviceID: idF2).buckets == [b2])
            #expect(try MetricsStore(baseDirectory: dirF2).loadBattery(deviceID: idF2).lastReading?.percent == 58)

            // F3. Explicit-clear `.s<ino>.owned.tmp` binds the verified staging inode (A-S3-71, N-S3-R24-01):
            //     Across BOTH history and battery, test BOTH (a) transient cleanup unlink failure followed by
            //     identical-byte distinct-inode substitution AND (b) live identical-byte substitution during
            //     cleanup with `failNextConflictRename = true` (failed conflict seal). Both same-store AND
            //     reopened sweeps MUST reject the substituted inode, seal it, protect the file, and preserve
            //     the substituted inode and exact bytes! Also verify legacy 2-part `.owned.tmp` compatibility.
            final class F3InoBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value: ino_t = 0
                func set(_ v: ino_t) { lock.withLock { value = v } }
                func get() -> ino_t { lock.withLock { value } }
            }
            final class F3StringBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value: String = ""
                func set(_ v: String) { lock.withLock { value = v } }
                func get() -> String { lock.withLock { value } }
            }
            final class F3DataBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value = Data()
                func set(_ v: Data) { lock.withLock { value = v } }
                func get() -> Data { lock.withLock { value } }
            }

            let calF3 = Calendar(identifier: .gregorian)
            for fileKind in ["history", "battery"] {
                for scenario in ["transientCleanupFailThenSub", "liveSubWithFailedSeal"] {
                    let dirF3 = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dirF3) }
                    let storeF3 = MetricsStore(baseDirectory: dirF3)
                    let idF3 = "dev-f3-\(fileKind)-\(scenario)"
                    let fileNameF3 = fileKind == "history" ? "history.json" : "battery.json"
                    let kindF3: MetricsDataKind = fileKind == "history" ? .history(deviceID: idF3) : .battery(deviceID: idF3)
                    try storeF3.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: idF3, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    if fileKind == "history" {
                        try storeF3.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idF3)
                    } else {
                        try storeF3.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: idF3)
                    }
                    let urlF3 = fileKind == "history" ? storeF3.historyURL(for: idF3) : storeF3.batteryURL(for: idF3)
                    let devDirF3 = urlF3.deletingLastPathComponent()

                    // Leave a pre-swap `.swap.tmp` file via `interruptAtStage = .beforeSwap`.
                    storeF3.interruptAtStage = .beforeSwap
                    #expect(throws: MetricsStoreError.self) {
                        if fileKind == "history" {
                            try storeF3.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idF3)
                        } else {
                            try storeF3.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 72, charging: false, recordedAt: now)), deviceID: idF3)
                        }
                    }
                    storeF3.interruptAtStage = nil

                    let clearStoreF3 = MetricsStore(baseDirectory: dirF3)
                    let subIno = F3InoBox()
                    let ownedNameBox = F3StringBox()
                    let subBytesBox = F3DataBox()

                    if scenario == "transientCleanupFailThenSub" {
                        clearStoreF3.failNextCleanupUnlink = true
                        let warn = fileKind == "history"
                            ? try clearStoreF3.clearHistory(deviceID: idF3)
                            : try clearStoreF3.clearBattery(deviceID: idF3)
                        #expect(warn != nil)
                        #expect(clearStoreF3.protectionError(for: kindF3) == nil)

                        let ownedName = try #require(
                            try FileManager.default.contentsOfDirectory(atPath: devDirF3.path)
                                .first { $0.hasPrefix(".\(fileNameF3).") && $0.hasSuffix(".owned.tmp") }
                        )
                        #expect(ownedName.contains(".s"))
                        ownedNameBox.set(ownedName)
                        let ownedURL = devDirF3.appendingPathComponent(ownedName)
                        let exactBytes = try Data(contentsOf: ownedURL)
                        subBytesBox.set(exactBytes)

                        // Replace promoted `.s<ino>.owned.tmp` with a distinct private 0600 single-link inode holding identical bytes!
                        let replacement = devDirF3.appendingPathComponent("ext-f3-owned-sub.tmp")
                        try exactBytes.write(to: replacement)
                        #expect(chmod(replacement.path, 0o600) == 0)
                        var rSt = stat()
                        #expect(lstat(replacement.path, &rSt) == 0)
                        subIno.set(rSt.st_ino)
                        #expect(rename(replacement.path, ownedURL.path) == 0)

                        // First sweep on SAME store fails conflict seal once to prove reopened sweep ALSO preserves it!
                        clearStoreF3.failNextConflictRename = true
                        let sweepSame = await clearStoreF3.pruneFilesOnDisk(relativeTo: now, calendar: calF3, batteryRetentionDays: 30)
                        #expect(!sweepSame.errors.isEmpty)
                        #expect(clearStoreF3.protectionError(for: kindF3) != nil)
                        var midSt = stat()
                        #expect(lstat(ownedURL.path, &midSt) == 0)
                        #expect(midSt.st_ino == subIno.get())
                    } else {
                        clearStoreF3.failNextConflictRename = true
                        clearStoreF3.beforeFinalCleanupUnlinkHook = { targetURL, name in
                            guard targetURL == urlF3, name.hasSuffix(".owned.tmp") else { return }
                            let ownedURL = devDirF3.appendingPathComponent(name)
                            guard let exactBytes = try? Data(contentsOf: ownedURL) else { return }
                            let replacement = devDirF3.appendingPathComponent("ext-f3-live-owned-sub.tmp")
                            try? exactBytes.write(to: replacement)
                            _ = chmod(replacement.path, 0o600)
                            var rSt = stat()
                            if lstat(replacement.path, &rSt) == 0 { subIno.set(rSt.st_ino) }
                            ownedNameBox.set(name)
                            subBytesBox.set(exactBytes)
                            _ = rename(replacement.path, ownedURL.path)
                        }
                        let warn = fileKind == "history"
                            ? try clearStoreF3.clearHistory(deviceID: idF3)
                            : try clearStoreF3.clearBattery(deviceID: idF3)
                        clearStoreF3.beforeFinalCleanupUnlinkHook = nil
                        #expect(warn != nil)
                        #expect(warn?.contains("conflict seal failed") == true)
                        #expect(ownedNameBox.get().contains(".s"))
                        #expect(clearStoreF3.protectionError(for: kindF3) != nil)

                        let ownedURL = devDirF3.appendingPathComponent(ownedNameBox.get())
                        var immSt = stat()
                        #expect(lstat(ownedURL.path, &immSt) == 0)
                        #expect(immSt.st_ino == subIno.get())

                        // Same-store sweep rejects substituted inode via `.s<origIno>`, seals it, and preserves inode + bytes!
                        let sweepSame = await clearStoreF3.pruneFilesOnDisk(relativeTo: now, calendar: calF3, batteryRetentionDays: 30)
                        #expect(!sweepSame.errors.isEmpty)
                    }

                    // Reopened sweep ALSO preserves the exact substituted inode and bytes (sealed at `.conflict.stage.tmp`)!
                    let reopenedF3 = MetricsStore(baseDirectory: dirF3)
                    let sweepReopened = await reopenedF3.pruneFilesOnDisk(relativeTo: now, calendar: calF3, batteryRetentionDays: 30)
                    if scenario == "transientCleanupFailThenSub" {
                        #expect(!sweepReopened.errors.isEmpty)
                        #expect(reopenedF3.protectionError(for: kindF3) != nil)
                    }

                    let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDirF3.path)
                    #expect(!postEntries.contains(ownedNameBox.get()))
                    let conflicts = postEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(conflicts.count == 1)
                    let sealedURL = devDirF3.appendingPathComponent(conflicts[0])
                    var survSt = stat()
                    #expect(lstat(sealedURL.path, &survSt) == 0)
                    #expect(survSt.st_ino == subIno.get())
                    #expect(try Data(contentsOf: sealedURL) == subBytesBox.get())
                }

                // Legacy 2-part `.owned.tmp` compatibility control: cleaned cleanly on sweep with zero false conflict.
                do {
                    let dirLegacy = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dirLegacy) }
                    let storeLegacy = MetricsStore(baseDirectory: dirLegacy)
                    let idLegacy = "dev-f3-legacy-owned-\(fileKind)"
                    let fileNameLegacy = fileKind == "history" ? "history.json" : "battery.json"
                    let kindLegacy: MetricsDataKind = fileKind == "history" ? .history(deviceID: idLegacy) : .battery(deviceID: idLegacy)
                    try storeLegacy.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: idLegacy, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    let devDirLegacy = storeLegacy.historyURL(for: idLegacy).deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: devDirLegacy, withIntermediateDirectories: true)
                    #expect(chmod(devDirLegacy.path, 0o700) == 0)
                    let legacyBytes = Data(#"{"schemaVersion":1,"buckets":[]}"#.utf8)
                    let legacyHex = SHA256.hash(data: legacyBytes).map { String(format: "%02x", $0) }.joined()
                    let legacyOwned = devDirLegacy.appendingPathComponent(".\(fileNameLegacy).\(UUID().uuidString).\(legacyHex).owned.tmp")
                    try legacyBytes.write(to: legacyOwned)
                    #expect(chmod(legacyOwned.path, 0o600) == 0)

                    let legacySweepStore = MetricsStore(baseDirectory: dirLegacy)
                    let sweepLegacy = await legacySweepStore.pruneFilesOnDisk(
                        relativeTo: now, calendar: calF3, batteryRetentionDays: 30
                    )
                    #expect(sweepLegacy.errors.isEmpty)
                    #expect(legacySweepStore.protectionError(for: kindLegacy) == nil)
                    let postLegacy = try FileManager.default.contentsOfDirectory(atPath: devDirLegacy.path)
                    #expect(!postLegacy.contains { $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
                }
            }
        }

        // G. Fresh salt creation verifies published `salt.key` contents and private mode BEFORE caching;
        //    an intervening replacement or deletion fails closed without caching inconsistent identity (A-S3-29)!
        do {
            let addr = "AA:BB:CC:DD:EE:29"
            // 1) Changed published salt
            let dirChanged = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirChanged) }
            let changedStore = MetricsStore(baseDirectory: dirChanged)
            let altSalt = Data((0..<32).map { UInt8(($0 * 7 + 3) & 0xFF) })
            changedStore.beforeSaltPublishVerifyHook = { saltURL in
                try? altSalt.write(to: saltURL, options: .atomic)
                chmod(saltURL.path, 0o600)
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try changedStore.deviceID(forRawAddress: addr)
            }
            changedStore.beforeSaltPublishVerifyHook = nil
            // Nothing inconsistent was cached -> retry reads the actual on-disk `altSalt` and matches fresh store!
            let idAfterRetry = try changedStore.deviceID(forRawAddress: addr)
            let idFresh = try MetricsStore(baseDirectory: dirChanged).deviceID(forRawAddress: addr)
            #expect(idAfterRetry == idFresh)
            #expect(idAfterRetry == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: altSalt))

            // 2) Missing published salt
            let dirMissing = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirMissing) }
            let missingStore = MetricsStore(baseDirectory: dirMissing)
            missingStore.beforeSaltPublishVerifyHook = { saltURL in
                try? FileManager.default.removeItem(at: saltURL)
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try missingStore.deviceID(forRawAddress: addr)
            }
            missingStore.beforeSaltPublishVerifyHook = nil
            // Retry creates a clean verified salt and matches fresh store!
            let idCreated = try missingStore.deviceID(forRawAddress: addr)
            let idCreatedFresh = try MetricsStore(baseDirectory: dirMissing).deviceID(forRawAddress: addr)
            #expect(idCreated == idCreatedFresh)
        }

        // H. Error-path staging cleanup verifies ownership & content before unlinking across failed creation,
        //    failed swap, and failed salt creation, preserving externally modified/replaced bytes (A-S3-30)!
        do {
            final class NameCapture: @unchecked Sendable {
                private let lock = NSLock()
                private var value: String?
                func set(_ v: String) { lock.withLock { value = v } }
                func get() -> String? { lock.withLock { value } }
            }

            // 1) Failed exclusive creation (EEXIST) with staging entry replaced by external bytes
            let dirCreate = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirCreate) }
            let storeC = MetricsStore(baseDirectory: dirCreate)
            let idC = "dev-errcleanup-create"
            let urlC = storeC.historyURL(for: idC)
            let devDirC = urlC.deletingLastPathComponent()
            let capturedC = NameCapture()
            storeC.beforeCommitHook = { action in
                if case .create(let u) = action, u == urlC {
                    try? extBytes.write(to: u, options: .atomic) // Forces RENAME_EXCL EEXIST
                }
            }
            storeC.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == urlC else { return }
                capturedC.set(name)
                try? extBytes.write(to: devDirC.appendingPathComponent(name), options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try storeC.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idC)
            }
            storeC.beforeCommitHook = nil
            storeC.beforeErrorCleanupHook = nil
            let errNameC = try #require(capturedC.get())
            // External replacement at `writeName` was NOT unlinked (either preserved untouched or sealed as conflict)!
            let entriesC = try FileManager.default.contentsOfDirectory(atPath: devDirC.path)
            let preservedC = entriesC.contains(errNameC)
                ? devDirC.appendingPathComponent(errNameC)
                : devDirC.appendingPathComponent(try #require(entriesC.first { $0.hasSuffix(".conflict.stage.tmp") }))
            #expect(try Data(contentsOf: preservedC) == extBytes)

            // 2) Failed RENAME_SWAP (ENOENT) with `.swap.tmp` replaced by external bytes
            let dirSwap = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirSwap) }
            let storeS = MetricsStore(baseDirectory: dirSwap)
            let idS = "dev-errcleanup-swap"
            try storeS.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idS)
            let urlS = storeS.historyURL(for: idS)
            let devDirS = urlS.deletingLastPathComponent()
            let capturedS = NameCapture()
            storeS.beforeCommitHook = { action in
                if case .replace(let u) = action, u == urlS {
                    try? FileManager.default.removeItem(at: u) // Forces RENAME_SWAP ENOENT
                }
            }
            storeS.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == urlS else { return }
                capturedS.set(name)
                try? extBytes.write(to: devDirS.appendingPathComponent(name), options: .atomic)
            }
            #expect(throws: MetricsStoreError.self) {
                try storeS.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idS)
            }
            storeS.beforeCommitHook = nil
            storeS.beforeErrorCleanupHook = nil
            let errNameS = try #require(capturedS.get())
            let entriesS = try FileManager.default.contentsOfDirectory(atPath: devDirS.path)
            let preservedS = entriesS.contains(errNameS)
                ? devDirS.appendingPathComponent(errNameS)
                : devDirS.appendingPathComponent(try #require(entriesS.first { $0.hasSuffix(".conflict.stage.tmp") }))
            #expect(try Data(contentsOf: preservedS) == extBytes)

            // 3) Failed salt creation (concurrent `salt.key` creation forcing RENAME_EXCL EEXIST) with
            //    staging entry `.salt.key.<tx>.<hex>.write.tmp` replaced by external bytes
            let dirSalt = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirSalt) }
            let storeSalt = MetricsStore(baseDirectory: dirSalt)
            let saltURL = dirSalt.appendingPathComponent("salt.key")
            let concurrentSalt = Data((0..<32).map { UInt8(($0 * 13 + 7) & 0xFF) })
            let capturedSalt = NameCapture()
            storeSalt.beforeCommitHook = { action in
                if case .create(let u) = action, u == saltURL {
                    try? concurrentSalt.write(to: saltURL, options: .atomic)
                    chmod(saltURL.path, 0o600)
                }
            }
            storeSalt.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURL else { return }
                capturedSalt.set(name)
                try? extBytes.write(to: dirSalt.appendingPathComponent(name), options: .atomic)
            }
            let derivedID = try storeSalt.deviceID(forRawAddress: "AA:BB:CC:DD:EE:30")
            storeSalt.beforeCommitHook = nil
            storeSalt.beforeErrorCleanupHook = nil
            #expect(derivedID == DeviceIdentity.deriveDeviceID(rawAddress: "AA:BB:CC:DD:EE:30", salt: concurrentSalt))
            // Sealed staging tampering diagnostic MUST be surfaced alongside the valid concurrent identity (A-S3-60).
            let saltDiag = try #require(storeSalt.lastError)
            #expect(saltDiag.contains("modified externally") || saltDiag.contains("preserved") || saltDiag.contains("unreadable"))
            let errNameSalt = try #require(capturedSalt.get())
            let entriesSalt = try FileManager.default.contentsOfDirectory(atPath: dirSalt.path)
            let preservedSalt = entriesSalt.contains(errNameSalt)
                ? dirSalt.appendingPathComponent(errNameSalt)
                : dirSalt.appendingPathComponent(try #require(entriesSalt.first { $0.hasSuffix(".conflict.stage.tmp") }))
            #expect(try Data(contentsOf: preservedSalt) == extBytes)
        }

        // I. Explicit clear (`clearHistory` & `clearBattery`) revalidates the canonical directory chain
        //    right before unlink and verifies absence afterward: substituting the device directory after
        //    pre-clear capture preserves the displaced original and reports clear failure (A-S3-32)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            for clearKind in ["history", "battery"] {
                let root = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: root) }
                let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
                let movedDev = root.appendingPathComponent("moved-clear-\(clearKind)", isDirectory: true)
                let store = MetricsStore(baseDirectory: metricsDir)
                let id = "dev-clear-dirmove-\(clearKind)"
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 77, charging: false, recordedAt: now)), deviceID: id)
                let targetURL = clearKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
                let canonicalDevDir = targetURL.deletingLastPathComponent()
                let origBytes = try Data(contentsOf: targetURL)

                store.beforeExplicitRemoveHook = { u in
                    guard u == targetURL else { return }
                    try? FileManager.default.moveItem(at: canonicalDevDir, to: movedDev)
                    try? FileManager.default.createDirectory(at: canonicalDevDir, withIntermediateDirectories: true)
                    try? extBytes.write(to: targetURL)
                }
                #expect(throws: MetricsStoreError.self) {
                    if clearKind == "history" {
                        try store.clearHistory(deviceID: id)
                    } else {
                        try store.clearBattery(deviceID: id)
                    }
                }
                store.beforeExplicitRemoveHook = nil
                // Displaced original survives intact in moved dir AND replacement canonical file survives untouched!
                let fileName = clearKind == "history" ? "history.json" : "battery.json"
                #expect(try Data(contentsOf: movedDev.appendingPathComponent(fileName)) == origBytes)
                #expect(try Data(contentsOf: targetURL) == extBytes)
            }
        }

        // H2. Pre-fsync open-descriptor cleanup (`safeUnlinkOpenTempFD`) verifies exact written contents:
        //     in-place same-inode modification during `beforeErrorCleanupHook` preserves external bytes for
        //     BOTH JSON and salt staging, while unchanged-file controls clean up cleanly (A-S3-30)!
        do {
            // 1) JSON staging fsync failure + in-place same-inode modification -> preserved as conflict
            let dirJ = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirJ) }
            let storeJ = MetricsStore(baseDirectory: dirJ)
            let idJ = "dev-prefsync-json"
            let urlJ = storeJ.historyURL(for: idJ)
            let devDirJ = urlJ.deletingLastPathComponent()
            storeJ.failNextFsync = true
            storeJ.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == urlJ else { return }
                let fd = open(devDirJ.appendingPathComponent(name).path, O_RDWR)
                if fd >= 0 {
                    overwriteViaOpenFD(fd, extBytes)
                    close(fd)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                try storeJ.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idJ)
            }
            storeJ.beforeErrorCleanupHook = nil
            #expect(storeJ.protectionError(for: .history(deviceID: idJ)) != nil)
            let entriesJ = try FileManager.default.contentsOfDirectory(atPath: devDirJ.path)
            let conflictsJ = entriesJ.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflictsJ.count == 1)
            #expect(try Data(contentsOf: devDirJ.appendingPathComponent(conflictsJ[0])) == extBytes)

            // 2) JSON unchanged-file control -> cleanly unlinked with zero residue
            let dirJC = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirJC) }
            let storeJC = MetricsStore(baseDirectory: dirJC)
            let idJC = "dev-prefsync-json-clean"
            let devDirJC = storeJC.historyURL(for: idJC).deletingLastPathComponent()
            storeJC.failNextFsync = true
            #expect(throws: MetricsStoreError.self) {
                try storeJC.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idJC)
            }
            #expect(storeJC.protectionError(for: .history(deviceID: idJC)) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDirJC.path).isEmpty)

            // 3) Salt staging fsync failure + in-place same-inode modification -> preserved as conflict
            let dirS = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirS) }
            let storeS = MetricsStore(baseDirectory: dirS)
            let saltURLS = dirS.appendingPathComponent("salt.key")
            storeS.failNextFsync = true
            storeS.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURLS else { return }
                let fd = open(dirS.appendingPathComponent(name).path, O_RDWR)
                if fd >= 0 {
                    overwriteViaOpenFD(fd, extBytes)
                    close(fd)
                }
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try storeS.deviceID(forRawAddress: "AA:BB:CC:DD:EE:31")
            }
            storeS.beforeErrorCleanupHook = nil
            let entriesS = try FileManager.default.contentsOfDirectory(atPath: dirS.path)
            let conflictsS = entriesS.filter { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflictsS.count == 1)
            #expect(try Data(contentsOf: dirS.appendingPathComponent(conflictsS[0])) == extBytes)

            // 4) Salt unchanged-file control -> cleanly unlinked with zero residue
            let dirSC = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirSC) }
            let storeSC = MetricsStore(baseDirectory: dirSC)
            storeSC.failNextFsync = true
            #expect(throws: MetricsStoreError.self) {
                _ = try storeSC.deviceID(forRawAddress: "AA:BB:CC:DD:EE:32")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dirSC.path).isEmpty)
        }

        // H3. Concurrent salt creation (`EEXIST`) combined with `Metrics/` directory replacement inside
        //     `beforeErrorCleanupHook` fails closed, preserves both salts, and caches NO stale identity (A-S3-35)!
        do {
            let root = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let metricsDir = root.appendingPathComponent("Metrics", isDirectory: true)
            let movedMetrics = root.appendingPathComponent("moved-salt-concurrent", isDirectory: true)
            let store = MetricsStore(baseDirectory: metricsDir)
            let saltURL = metricsDir.appendingPathComponent("salt.key")
            let saltA = Data((0..<32).map { UInt8(($0 * 5 + 1) & 0xFF) })
            let saltB = Data((0..<32).map { UInt8(($0 * 9 + 7) & 0xFF) })
            let addr = "AA:BB:CC:DD:EE:35"

            store.beforeCommitHook = { action in
                if case .create(let u) = action, u == saltURL {
                    try? saltA.write(to: saltURL, options: .atomic)
                    chmod(saltURL.path, 0o600)
                }
            }
            store.beforeErrorCleanupHook = { targetURL, _ in
                guard targetURL == saltURL else { return }
                try? FileManager.default.moveItem(at: metricsDir, to: movedMetrics)
                try? FileManager.default.createDirectory(at: metricsDir, withIntermediateDirectories: true)
                chmod(metricsDir.path, 0o700)
                try? saltB.write(to: saltURL, options: .atomic)
                chmod(saltURL.path, 0o600)
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try store.deviceID(forRawAddress: addr)
            }
            store.beforeCommitHook = nil
            store.beforeErrorCleanupHook = nil

            // Both salts survive untouched; store did NOT cache `saltA` (subsequent call still fails directory
            // identity check rather than returning a cached ID from `saltA`; fresh store reads `saltB`).
            #expect(try Data(contentsOf: movedMetrics.appendingPathComponent("salt.key")) == saltA)
            #expect(try Data(contentsOf: saltURL) == saltB)
            #expect(throws: MetricsStoreError.self) {
                _ = try store.deviceID(forRawAddress: addr)
            }
            let freshID = try MetricsStore(baseDirectory: metricsDir).deviceID(forRawAddress: addr)
            #expect(freshID == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: saltB))
        }

        // J. Renaming an already trusted device directory within `devices/` (including case-only rename on
        //    case-insensitive volumes) is rejected BEFORE cleanup, trust establishment, or retention mutation,
        //    while genuine unindexed devices still prune normally (A-S3-34)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let expiredBucket = HourBucket(key: HourBucketKey(year: 2024, month: 1, day: 10, hour: 9, utcOffsetSeconds: 0), seconds: 900)
            let freshBucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:34"
            let origID = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: origID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [freshBucket]), deviceID: origID)
            let expiredSeg = DischargeSegment(recordedAt: now.addingTimeInterval(-60 * 86_400), durationSeconds: 3600, dropPercent: 10)
            try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: now)), deviceID: origID)

            // Also seed a genuine unindexed device directory with a distinct inode & expired history!
            let unindexedID = "dev-genuine-unindexed"
            let devicesDir = dir.appendingPathComponent("devices", isDirectory: true)
            let unindexedDir = devicesDir.appendingPathComponent(unindexedID, isDirectory: true)
            try FileManager.default.createDirectory(at: unindexedDir, withIntermediateDirectories: true)
            chmod(unindexedDir.path, 0o700)
            let unindexedExpiredData = try BloodMetricsBridge.encodeHistoryJSON(
                HistoryStoreFile(buckets: [expiredBucket]), label: "history.json"
            )
            let unindexedHistURL = unindexedDir.appendingPathComponent("history.json")
            try unindexedExpiredData.write(to: unindexedHistURL)
            chmod(unindexedHistURL.path, 0o600)

            let metrics = ListeningMetrics(store: store, clock: FakeMetricsClock(now: now, monotonicSeconds: 9000, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            metrics.connect(address: addr)

            // Rename trusted `devices/<origID>` -> `devices/dev-renamed-alias`, and plant valid externally
            // modified JSON containing expired records inside it!
            let renamedID = "dev-renamed-alias"
            let origDir = devicesDir.appendingPathComponent(origID, isDirectory: true)
            let renamedDir = devicesDir.appendingPathComponent(renamedID, isDirectory: true)
            try FileManager.default.moveItem(at: origDir, to: renamedDir)
            let extExpiredHist = try BloodMetricsBridge.encodeHistoryJSON(
                HistoryStoreFile(buckets: [expiredBucket]), label: "history.json"
            )
            let extExpiredBat = try BloodMetricsBridge.encodeBatteryJSON(
                BatteryStoreFile(segments: [expiredSeg], lastReading: nil), label: "battery.json"
            )
            try extExpiredHist.write(to: renamedDir.appendingPathComponent("history.json"), options: .atomic)
            try extExpiredBat.write(to: renamedDir.appendingPathComponent("battery.json"), options: .atomic)

            await metrics.enforceRetentionNow()
            metrics.stop()

            // Renamed trusted directory MUST NOT be pruned or mutated through either name, and BOTH names are protected!
            #expect(try Data(contentsOf: renamedDir.appendingPathComponent("history.json")) == extExpiredHist)
            #expect(try Data(contentsOf: renamedDir.appendingPathComponent("battery.json")) == extExpiredBat)
            #expect(store.protectionError(for: .history(deviceID: origID)) != nil)
            #expect(store.protectionError(for: .battery(deviceID: origID)) != nil)
            #expect(store.protectionError(for: .history(deviceID: renamedID)) != nil)
            #expect(store.protectionError(for: .battery(deviceID: renamedID)) != nil)
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [freshBucket]), deviceID: origID)
            }
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [freshBucket]), deviceID: renamedID)
            }
            #expect(try Data(contentsOf: renamedDir.appendingPathComponent("history.json")) == extExpiredHist)

            // Genuine unindexed device control WAS legitimately pruned (expired empty history removed)!
            #expect(!FileManager.default.fileExists(atPath: unindexedHistURL.path))

            // On case-insensitive filesystems (e.g. default macOS APFS), a case-only rename of a trusted
            // device directory MUST also be detected and protected without pruning (A-S3-34)!
            let dirCase = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirCase) }
            let probeLower = dirCase.appendingPathComponent("case-probe")
            let probeUpper = dirCase.appendingPathComponent("CASE-PROBE")
            try Data("x".utf8).write(to: probeLower)
            let isCaseInsensitive = FileManager.default.fileExists(atPath: probeUpper.path)
            try? FileManager.default.removeItem(at: probeLower)
            if isCaseInsensitive {
                let cStore = MetricsStore(baseDirectory: dirCase)
                let cID = "dev-case-trusted"
                try cStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: cID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try cStore.saveHistory(HistoryStoreFile(buckets: [freshBucket]), deviceID: cID)
                let cDevDir = dirCase.appendingPathComponent("devices", isDirectory: true).appendingPathComponent(cID, isDirectory: true)
                let cUpperID = cID.uppercased()
                let cUpperDir = dirCase.appendingPathComponent("devices", isDirectory: true).appendingPathComponent(cUpperID, isDirectory: true)
                try FileManager.default.moveItem(at: cDevDir, to: cUpperDir)
                try extExpiredHist.write(to: cUpperDir.appendingPathComponent("history.json"), options: .atomic)
                let cSweep = await cStore.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(!cSweep.errors.isEmpty)
                #expect(try Data(contentsOf: cUpperDir.appendingPathComponent("history.json")) == extExpiredHist)
                #expect(cStore.protectionError(for: .history(deviceID: cID)) != nil)
                #expect(cStore.protectionError(for: .history(deviceID: cUpperID)) != nil)
            }

            // J2. Mid-sweep renames inside `beforeSweepDeviceBatteryHook` (both sibling rename AND case-only APFS
            //     rename) with a previously unloaded/untrusted `battery.json` and non-0o700 directory mode MUST NOT
            //     mutate bytes, `fchmod` the renamed directory, or register trust, while genuine unindexed devices
            //     still prune normally (A-S3-34)!
            for renameKind in (isCaseInsensitive ? ["sibling", "caseOnly"] : ["sibling"]) {
                let dirMid = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirMid) }
                let mStore = MetricsStore(baseDirectory: dirMid)
                let mID = "dev-midsweep-\(renameKind == "caseOnly" ? "case" : "sib")"
                let targetID = renameKind == "caseOnly" ? mID.uppercased() : "dev-midsweep-renamed"
                try mStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: mID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try mStore.saveHistory(HistoryStoreFile(buckets: [freshBucket]), deviceID: mID)
                let mDevicesDir = dirMid.appendingPathComponent("devices", isDirectory: true)
                let mOrigDir = mDevicesDir.appendingPathComponent(mID, isDirectory: true)
                let mRenamedDir = mDevicesDir.appendingPathComponent(targetID, isDirectory: true)
                // Plant a previously unloaded/untrusted `battery.json` directly on disk (never loaded into mStore)!
                try extExpiredBat.write(to: mOrigDir.appendingPathComponent("battery.json"), options: .atomic)
                chmod(mOrigDir.appendingPathComponent("battery.json").path, 0o600)

                // Genuine unindexed sibling device with distinct inode & expired history to prove control pruning!
                let mUnidxDir = mDevicesDir.appendingPathComponent("dev-midsweep-unindexed", isDirectory: true)
                try FileManager.default.createDirectory(at: mUnidxDir, withIntermediateDirectories: true)
                chmod(mUnidxDir.path, 0o700)
                let mUnidxHist = mUnidxDir.appendingPathComponent("history.json")
                try unindexedExpiredData.write(to: mUnidxHist)
                chmod(mUnidxHist.path, 0o600)

                mStore.beforeSweepDeviceBatteryHook = { seenID in
                    guard seenID == mID else { return }
                    chmod(mOrigDir.path, 0o755)
                    try? FileManager.default.moveItem(at: mOrigDir, to: mRenamedDir)
                }
                let mSweep = await mStore.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                mStore.beforeSweepDeviceBatteryHook = nil

                #expect(!mSweep.errors.isEmpty)
                #expect(try Data(contentsOf: mRenamedDir.appendingPathComponent("battery.json")) == extExpiredBat)
                var renamedDirStat = stat()
                #expect(lstat(mRenamedDir.path, &renamedDirStat) == 0)
                #expect((renamedDirStat.st_mode & 0o777) == 0o755)
                #expect(mStore.protectionError(for: .battery(deviceID: mID)) != nil)
                #expect(mStore.protectionError(for: .battery(deviceID: targetID)) != nil)
                #expect(mStore.protectionError(for: .history(deviceID: mID)) != nil)
                #expect(mStore.protectionError(for: .history(deviceID: targetID)) != nil)
                #expect(throws: MetricsStoreError.self) {
                    try mStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 55, charging: false, recordedAt: now)), deviceID: mID)
                }
                #expect(throws: MetricsStoreError.self) {
                    try mStore.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 55, charging: false, recordedAt: now)), deviceID: targetID)
                }
                #expect(try Data(contentsOf: mRenamedDir.appendingPathComponent("battery.json")) == extExpiredBat)
                #expect(!FileManager.default.fileExists(atPath: mUnidxHist.path))
            }
        }

        // K. Fresh replacement canonical loss after displaced-file read/hash (before trust advancement) AND
        //    at final cleanup MUST preserve original A across reopen + sweep, never advance trust incorrectly,
        //    and prevent an absent/corrupt/replaced index receipt from claiming calibration notice (A-S3-38)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let utc = TimeZone(secondsFromGMT: 0)!
            let accurateRuns = (0..<5).map { idx in
                DischargeSegment(
                    recordedAt: now.addingTimeInterval(Double(-5 + idx) * 3600),
                    durationSeconds: 3600, dropPercent: 10,
                    calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
                )
            }

            // K1. History fresh replacement: disappearance, corruption, and unrelated valid replacement inside `afterFinalDisplacedReadHook`
            for hookMode in ["remove", "corrupt", "unrelatedValid"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-fresh-loss-\(hookMode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)

                store.afterFinalDisplacedReadHook = { targetURL in
                    guard targetURL == url else { return }
                    switch hookMode {
                    case "remove":
                        try? FileManager.default.removeItem(at: url)
                    case "corrupt":
                        try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                    default:
                        try? extBytes.write(to: url, options: .atomic)
                    }
                }
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }
                store.afterFinalDisplacedReadHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }

                // Original A MUST survive reopening and sweeping in `.conflict.stage.tmp`!
                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
            }

            // K2. Calibration notice claim (`index.json`): canonical disappearance/corruption/replacement inside
            //     `afterFinalDisplacedReadHook` MUST return `false`, preserve original `index.json`, and protect `.index`!
            let altIndexBytes = try BloodMetricsBridge.encodeIndexJSON(
                MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 99, devices: []), label: "index.json"
            )
            for hookMode in ["remove", "corrupt", "unrelatedValid"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let seedStore = MetricsStore(baseDirectory: dir)
                let addr = "AA:BB:CC:DD:EE:38"
                let id = try seedStore.deviceID(forRawAddress: addr)
                try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)
                let idxURL = dir.appendingPathComponent("index.json")

                let store = MetricsStore(baseDirectory: dir)
                let metrics = ListeningMetrics(
                    store: store,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9200, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                metrics.connect(address: addr)
                metrics.sampleBattery(Battery(percent: 65, charging: false))
                let origIdx = try Data(contentsOf: idxURL)

                store.afterFinalDisplacedReadHook = { targetURL in
                    guard targetURL == idxURL else { return }
                    switch hookMode {
                    case "remove":
                        try? FileManager.default.removeItem(at: idxURL)
                    case "corrupt":
                        try? Data("{corrupt".utf8).write(to: idxURL, options: .atomic)
                    default:
                        try? altIndexBytes.write(to: idxURL, options: .atomic)
                    }
                }
                let claimed = metrics.claimCalibrationNotice(for: id)
                store.afterFinalDisplacedReadHook = nil
                #expect(claimed == false)
                #expect(metrics.storageError != nil)
                #expect(store.protectionError(for: .index) != nil)
                metrics.stop()

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: dir.appendingPathComponent(conflicts[0])) == origIdx)
            }

            // K3. Fresh replacement final cleanup boundary (`afterFinalCleanupDigestHook`): canonical disappearance,
            //     corruption, AND unrelated valid replacement right before `unlinkat(swapName)` MUST preserve
            //     original A as `.conflict.stage.tmp`, reconcile premature trust, AND prevent calibration notice
            //     claims from returning `true` without a surviving receipt (A-S3-38)!
            for hookMode in ["remove", "corrupt", "unrelatedValid"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-fresh-cleanup-\(hookMode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)

                store.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == url else { return }
                    switch hookMode {
                    case "remove":
                        try? FileManager.default.removeItem(at: url)
                    case "corrupt":
                        try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                    default:
                        try? extBytes.write(to: url, options: .atomic)
                    }
                }
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }
                store.afterFinalCleanupDigestHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)

                // Calibration claim (`index.json`) with late canonical loss inside `afterFinalCleanupDigestHook`
                // MUST return `false`, protect `.index`, and preserve original `index.json` across reopen + sweep!
                let dirIdx = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirIdx) }
                let seedIdxStore = MetricsStore(baseDirectory: dirIdx)
                let addrIdx = "AA:BB:CC:DD:EE:39"
                let idIdx = try seedIdxStore.deviceID(forRawAddress: addrIdx)
                try seedIdxStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: idIdx, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try seedIdxStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: idIdx)
                let idxURL = dirIdx.appendingPathComponent("index.json")

                let liveIdxStore = MetricsStore(baseDirectory: dirIdx)
                let idxMetrics = ListeningMetrics(
                    store: liveIdxStore,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9300, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                idxMetrics.connect(address: addrIdx)
                idxMetrics.sampleBattery(Battery(percent: 65, charging: false))
                let origIdxA = try Data(contentsOf: idxURL)

                liveIdxStore.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == idxURL else { return }
                    switch hookMode {
                    case "remove":
                        try? FileManager.default.removeItem(at: idxURL)
                    case "corrupt":
                        try? Data("{corrupt".utf8).write(to: idxURL, options: .atomic)
                    default:
                        try? altIndexBytes.write(to: idxURL, options: .atomic)
                    }
                }
                let claimed = idxMetrics.claimCalibrationNotice(for: idIdx)
                liveIdxStore.afterFinalCleanupDigestHook = nil
                #expect(claimed == false)
                #expect(idxMetrics.storageError != nil)
                #expect(liveIdxStore.protectionError(for: .index) != nil)
                idxMetrics.stop()

                let reopenedIdx = MetricsStore(baseDirectory: dirIdx)
                _ = await reopenedIdx.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let idxConflicts = try FileManager.default.contentsOfDirectory(atPath: dirIdx.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(idxConflicts.count == 1)
                #expect(try Data(contentsOf: dirIdx.appendingPathComponent(idxConflicts[0])) == origIdxA)
            }

            // K4. Replacement retains `.swap.tmp(A, B)` through final cleanup and recovery: BOTH failed
            //     conflict sealing (`failNextConflictRename = true`) AND `.afterSwapBeforeUnlink` interruption
            //     followed by missing/corrupt B MUST preserve A byte-for-byte across reopen + sweep (A-S3-42)!
            for failureKind in ["failedConflictSeal", "interruptedAfterSwap"] {
                for lossMode in ["remove", "corrupt"] {
                    let dir = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let store = MetricsStore(baseDirectory: dir)
                    let id = "dev-swap-retain-\(failureKind)-\(lossMode)"
                    try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    let url = store.historyURL(for: id)
                    let devDir = url.deletingLastPathComponent()
                    let origA = try Data(contentsOf: url)

                    if failureKind == "failedConflictSeal" {
                        store.failNextConflictRename = true
                        store.afterFinalCleanupDigestHook = { targetURL, _ in
                            guard targetURL == url else { return }
                            if lossMode == "remove" {
                                try? FileManager.default.removeItem(at: url)
                            } else {
                                try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                            }
                        }
                        #expect(throws: MetricsStoreError.self) {
                            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                        }
                        store.afterFinalCleanupDigestHook = nil
                        // `.swap.tmp(A, B)` stayed on disk (NOT single-digest `.owned.tmp`)!
                        let preEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                        #expect(preEntries.contains { $0.hasSuffix(".swap.tmp") })
                        #expect(!preEntries.contains { $0.hasSuffix(".owned.tmp") })
                    } else {
                        store.interruptAtStage = .afterSwapBeforeUnlink
                        #expect(throws: MetricsStoreError.self) {
                            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                        }
                        store.interruptAtStage = nil
                        let preEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                        #expect(preEntries.contains { $0.hasSuffix(".swap.tmp") })
                        #expect(!preEntries.contains { $0.hasSuffix(".owned.tmp") })
                        if lossMode == "remove" {
                            try FileManager.default.removeItem(at: url)
                        } else {
                            try Data("{corrupt".utf8).write(to: url, options: .atomic)
                        }
                    }

                    // Reopen + sweep (even with another failed conflict seal on first sweep!) MUST preserve A byte-for-byte!
                    let reopened1 = MetricsStore(baseDirectory: dir)
                    reopened1.failNextConflictRename = true
                    let sweep1 = await reopened1.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    #expect(!sweep1.errors.isEmpty)
                    #expect(reopened1.protectionError(for: .history(deviceID: id)) != nil)
                    let midSwaps = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".swap.tmp") }
                    #expect(midSwaps.count == 1)
                    #expect(try Data(contentsOf: devDir.appendingPathComponent(midSwaps[0])) == origA)

                    let reopened2 = MetricsStore(baseDirectory: dir)
                    let sweep2 = await reopened2.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    #expect(!sweep2.errors.isEmpty)
                    let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(conflicts.count == 1)
                    #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
                }
            }

            // K5. One-shot Blood index decoder failure during post-swap verification MUST safely restore original A
            //     so reopening with a healthy decoder delivers the calibration notice EXACTLY ONCE (A-S3-44)!
            do {
                defer { resetBridgeHooks() }
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let seedStore = MetricsStore(baseDirectory: dir)
                let addr = "AA:BB:CC:DD:EE:44"
                let id = try seedStore.deviceID(forRawAddress: addr)
                try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)
                let idxURL = dir.appendingPathComponent("index.json")

                let liveStore = MetricsStore(baseDirectory: dir)
                let metrics = ListeningMetrics(
                    store: liveStore,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9400, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                metrics.connect(address: addr)
                metrics.sampleBattery(Battery(percent: 65, charging: false))

                liveStore.afterFinalDisplacedReadHook = { targetURL in
                    guard targetURL == idxURL else { return }
                    BloodMetricsBridge.decodeIndexJSONHook = { _, _ in
                        BloodMetricsBridge.decodeIndexJSONHook = nil
                        return muffle_core_metrics_JsonCodecResult(
                            status: 1, found_version: 0, count: 0, required_bytes: 0,
                            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
                            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
                        )
                    }
                }
                let firstClaim = metrics.claimCalibrationNotice(for: id)
                liveStore.afterFinalDisplacedReadHook = nil
                BloodMetricsBridge.decodeIndexJSONHook = nil
                #expect(firstClaim == false)
                #expect(liveStore.protectionError(for: .index) == nil)
                metrics.stop()

                // Healthy reopen sees restored original index (`calibrationNoticeShown != true`) -> delivers ONCE!
                let reopenedMetrics = ListeningMetrics(
                    store: MetricsStore(baseDirectory: dir),
                    clock: FakeMetricsClock(now: now.addingTimeInterval(60), monotonicSeconds: 9460, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                reopenedMetrics.connect(address: addr)
                reopenedMetrics.sampleBattery(Battery(percent: 64, charging: false))
                #expect(reopenedMetrics.claimCalibrationNotice(for: id) == true)
                #expect(reopenedMetrics.claimCalibrationNotice(for: id) == false)
                reopenedMetrics.stop()

                let thirdMetrics = ListeningMetrics(
                    store: MetricsStore(baseDirectory: dir),
                    clock: FakeMetricsClock(now: now.addingTimeInterval(120), monotonicSeconds: 9520, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                thirdMetrics.connect(address: addr)
                thirdMetrics.sampleBattery(Battery(percent: 63, charging: false))
                #expect(thirdMetrics.claimCalibrationNotice(for: id) == false)
                thirdMetrics.stop()
            }
        }

        // L. Incomplete directory enumeration (`readdir` failure after first entry) MUST surface a retryable error,
        //    keep untouched trusted device files writable, and keep outstanding swaps protected until full scan (A-S3-39)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)
            let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 12, utcOffsetSeconds: 0), seconds: 1500)

            // L1. Device enumeration failure during `pruneFilesOnDisk`: unvisited trusted devices stay writable!
            let dir1 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir1) }
            let store1 = MetricsStore(baseDirectory: dir1)
            let idA = "dev-enum-a"
            let idB = "dev-enum-b"
            try store1.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
                MetricsDeviceRecord(id: idA, alias: "XM6-A", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now),
                MetricsDeviceRecord(id: idB, alias: "XM6-B", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store1.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idA)
            try store1.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idB)
            let devicesDir1 = dir1.appendingPathComponent("devices", isDirectory: true).standardizedFileURL

            store1.failDirectoryEnumerationAfterFirstEntryHook = { seenDir in
                seenDir.standardizedFileURL == devicesDir1 ? EIO : nil
            }
            let failedSweep = await store1.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            store1.failDirectoryEnumerationAfterFirstEntryHook = nil
            #expect(!failedSweep.errors.isEmpty)
            #expect(store1.protectionError(for: .history(deviceID: idA)) == nil)
            #expect(store1.protectionError(for: .history(deviceID: idB)) == nil)
            try store1.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idA)
            try store1.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idB)
            #expect(try MetricsStore(baseDirectory: dir1).loadHistory(deviceID: idA).buckets == [b2])
            #expect(try MetricsStore(baseDirectory: dir1).loadHistory(deviceID: idB).buckets == [b2])

            // L2. Swap enumeration failure during `resolveOwnedSwapsForLiveCanonical`: canonical B AND `.swap.tmp` stay protected!
            let dir2 = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir2) }
            let store2 = MetricsStore(baseDirectory: dir2)
            let idS = "dev-enum-swap"
            try store2.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: idS, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store2.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idS)
            store2.failNextCleanupUnlink = true
            try store2.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: idS)
            let url2 = store2.historyURL(for: idS)
            let devDir2 = url2.deletingLastPathComponent().standardizedFileURL
            let bytesB2 = try Data(contentsOf: url2)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir2.path).contains { $0.hasSuffix(".swap.tmp") })

            store2.failDirectoryEnumerationAfterFirstEntryHook = { seenDir in
                seenDir.standardizedFileURL == devDir2 ? EIO : nil
            }
            #expect(throws: MetricsStoreError.self) {
                try store2.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: idS)
            }
            let gen2 = store2.currentGeneration(for: .history(deviceID: idS))
            #expect(throws: MetricsStoreError.self) {
                try store2.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: idS, generation: gen2, removeIfEmpty: true)
            }
            store2.failDirectoryEnumerationAfterFirstEntryHook = nil

            #expect(store2.protectionError(for: .history(deviceID: idS)) == nil)
            #expect(try Data(contentsOf: url2) == bytesB2)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir2.path).contains { $0.hasSuffix(".swap.tmp") })

            // Once enumeration succeeds, subsequent save resolves the swap cleanly and succeeds!
            try store2.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: idS)
            #expect(try MetricsStore(baseDirectory: dir2).loadHistory(deviceID: idS).buckets == [b3])
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir2.path).contains { $0.hasSuffix(".swap.tmp") }))
        }

        // M. Exclusive link count (`st_nlink == 1`) is verified BEFORE any `fchmod` on displaced files, and
        //    displaced `fchmod` failures are handled explicitly on both replacement and automatic removal (A-S3-40)!
        do {
            let now = Date(timeIntervalSince1970: 1_797_595_200)

            // M1. Static AND concurrent hard-linked `0400` backup fixtures across BOTH replacement and automatic removal!
            for timing in ["static", "concurrent"] {
                for opKind in ["replace", "autoRemove"] {
                    let dir = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let store = MetricsStore(baseDirectory: dir)
                    let id = "dev-hardlink-\(timing)-\(opKind)"
                    try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    let url = store.historyURL(for: id)
                    let devDir = url.deletingLastPathComponent()
                    let backupURL = dir.appendingPathComponent("hardlink-backup.json")
                    let origBytes = try Data(contentsOf: url)

                    if timing == "static" {
                        #expect(chmod(url.path, 0o400) == 0)
                        #expect(link(url.path, backupURL.path) == 0)
                    } else {
                        store.beforeTrustAdvanceHook = { _ in
                            guard let staged = (try? FileManager.default.contentsOfDirectory(atPath: devDir.path))?
                                .first(where: { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".remove.tmp") }) else { return }
                            let stagedPath = devDir.appendingPathComponent(staged).path
                            _ = chmod(stagedPath, 0o400)
                            _ = link(stagedPath, backupURL.path)
                        }
                    }

                    #expect(throws: MetricsStoreError.self) {
                        if opKind == "replace" {
                            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                        } else {
                            let gen = store.currentGeneration(for: .history(deviceID: id))
                            try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                        }
                    }
                    store.beforeTrustAdvanceHook = nil
                    #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                    // Backup bytes AND exact `0400` permissions MUST remain untouched!
                    #expect(try Data(contentsOf: backupURL) == origBytes)
                    #expect(try Data(contentsOf: url) == origBytes)
                    var bStat = stat()
                    #expect(lstat(backupURL.path, &bStat) == 0)
                    #expect((bStat.st_mode & 0o777) == 0o400)
                    #expect(bStat.st_nlink == 2)
                }
            }

            // M2. Explicit `failNextDisplacedChmod` handling on loose legacy `0644` single-link files:
            //     clean rollback/restore preserves uncommitted retryability on both replacement and automatic removal!
            for opKind in ["replace", "autoRemove"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-fchmod-fail-\(opKind)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let origBytes = try Data(contentsOf: url)
                #expect(chmod(url.path, 0o644) == 0)

                store.failNextDisplacedChmod = true
                #expect(throws: MetricsStoreError.self) {
                    if opKind == "replace" {
                        try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    } else {
                        let gen = store.currentGeneration(for: .history(deviceID: id))
                        try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                    }
                }
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                #expect(try Data(contentsOf: url) == origBytes)

                // Subsequent retry succeeds cleanly!
                if opKind == "replace" {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
                } else {
                    let gen = store.currentGeneration(for: .history(deviceID: id))
                    try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                    #expect(!FileManager.default.fileExists(atPath: url.path))
                }
            }

            // M3. Single-link `0644` original moved to a backup during `afterFinalDisplacedReadHook` MUST NOT
            //     have its backup permissions modified before detecting disappearance, while preserving accurate
            //     commit outcome and protection across BOTH replacement and automatic removal (A-S3-43)!
            for opKind in ["replace", "autoRemove"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-moved-0644-\(opKind)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let backupURL = dir.appendingPathComponent("moved-backup.json")
                let origBytes = try Data(contentsOf: url)
                #expect(chmod(url.path, 0o644) == 0)

                store.afterFinalDisplacedReadHook = { targetURL in
                    guard targetURL == url else { return }
                    guard let staged = (try? FileManager.default.contentsOfDirectory(atPath: devDir.path))?
                        .first(where: { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".remove.tmp") }) else { return }
                    try? FileManager.default.moveItem(at: devDir.appendingPathComponent(staged), to: backupURL)
                }
                #expect(throws: MetricsStoreError.self) {
                    if opKind == "replace" {
                        try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    } else {
                        let gen = store.currentGeneration(for: .history(deviceID: id))
                        try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                    }
                }
                store.afterFinalDisplacedReadHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                // Moved backup keeps exact original bytes AND exact `0644` permissions (zero `fchmod`!)
                #expect(try Data(contentsOf: backupURL) == origBytes)
                var movedStat = stat()
                #expect(lstat(backupURL.path, &movedStat) == 0)
                #expect((movedStat.st_mode & 0o777) == 0o644)
                #expect(movedStat.st_nlink == 1)
                if opKind == "replace" {
                    #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
                } else {
                    #expect(!FileManager.default.fileExists(atPath: url.path))
                }
            }

            // M4. Blocked rollback/restore under `failNextDisplacedChmod = true` MUST store and throw an
            //     integrity failure (`isIntegrityFailure == true`) so `ListeningMetrics` marks the kind
            //     protected instead of endlessly retrying against `protectedFiles` (N-S3-R12-01)!
            do {
                let utc = TimeZone(secondsFromGMT: 0)!

                // M4a. Automatic removal: external file appears at `history.json` before `restoreOrMarkConflict()`
                let dirR = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirR) }
                let storeR = MetricsStore(baseDirectory: dirR)
                let idR = "dev-fchmod-blocked-remove"
                try storeR.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: idR, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try storeR.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idR)
                let urlR = storeR.historyURL(for: idR)
                let devDirR = urlR.deletingLastPathComponent()
                let origR = try Data(contentsOf: urlR)
                #expect(chmod(urlR.path, 0o644) == 0)

                storeR.failNextDisplacedChmod = true
                storeR.beforeRemoveRollbackHook = { targetURL in
                    guard targetURL == urlR else { return }
                    try? extBytes.write(to: urlR, options: .atomic)
                }
                do {
                    let genR = storeR.currentGeneration(for: .history(deviceID: idR))
                    try storeR.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: idR, generation: genR, removeIfEmpty: true)
                    Issue.record("Expected integrity failure on blocked remove restore")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                storeR.beforeRemoveRollbackHook = nil
                #expect(storeR.protectionError(for: .history(deviceID: idR)) != nil)
                #expect(try Data(contentsOf: urlR) == extBytes)
                let rConflicts = try FileManager.default.contentsOfDirectory(atPath: devDirR.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(rConflicts.count == 1)
                #expect(try Data(contentsOf: devDirR.appendingPathComponent(rConflicts[0])) == origR)

                // M4b. Replacement blocked rollback where canonical B SURVIVES (`beforeRollbackSwapHook`
                //      prevents swap by moving `swapName`), verifying `isIntegrityFailure == true`, protection set,
                //      and `ListeningMetrics` marking the kind protected instead of retrying!
                let dirW = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dirW) }
                let storeW = MetricsStore(baseDirectory: dirW)
                let addrW = "AA:BB:CC:DD:EE:40"
                let idW = try storeW.deviceID(forRawAddress: addrW)
                try storeW.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: idW, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try storeW.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)), deviceID: idW)
                let batURLW = storeW.batteryURL(for: idW)
                let devDirW = batURLW.deletingLastPathComponent()
                let displacedBackupW = dirW.appendingPathComponent("displaced-w.json")
                let origBatW = try Data(contentsOf: batURLW)
                #expect(chmod(batURLW.path, 0o644) == 0)

                let metricsW = ListeningMetrics(
                    store: storeW,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9600, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    saveDebounceDelay: .seconds(60),
                    retentionSweepInterval: .zero
                )
                metricsW.connect(address: addrW)
                metricsW.sampleBattery(Battery(percent: 72, charging: false))
                storeW.failNextDisplacedChmod = true
                storeW.beforeRollbackSwapHook = { targetURL in
                    guard targetURL == batURLW else { return }
                    guard let swap = (try? FileManager.default.contentsOfDirectory(atPath: devDirW.path))?
                        .first(where: { $0.hasSuffix(".swap.tmp") }) else { return }
                    try? FileManager.default.moveItem(at: devDirW.appendingPathComponent(swap), to: displacedBackupW)
                }
                metricsW.stop()
                storeW.beforeRollbackSwapHook = nil

                #expect(storeW.protectionError(for: .battery(deviceID: idW)) != nil)
                #expect(storeW.pendingSaveCount == 0)
                #expect(try Data(contentsOf: displacedBackupW) == origBatW)
                #expect(try MetricsStore(baseDirectory: dirW).loadBattery(deviceID: idW).lastReading?.percent == 72)
                do {
                    try storeW.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 71, charging: false, recordedAt: now)), deviceID: idW)
                    Issue.record("Expected protected integrity error")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
            }
        }
    }

    @Test("Contradictory successful counts, retry size mismatches, and pending flushes fail closed and preserve disk data (A-S3-01b)")
    func contradictoryWrittenRequiredCountsFailClosed() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let bucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 1800)
        let seg = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 10)
        let contradictoryZeroWritten = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 1)
        let contradictoryNonzero = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 12, required: 24)
        let contradictoryOverCap = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 99, required: 99)
        let contradictoryOversizedJSON = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 40_000_000, required: 40_000_000)
        let contradictoryEmptyJSON = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 0)

        // Direct bridge rejection for filter, merge, prune, and all 3 JSON encoders:
        // include BOTH contradictory counts AND internally consistent zero (0, 0) / unwritten in-range (1, 1) outputs (A-S3-01b, A-S3-26)!
        let consistentZero = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 0)
        let unwrittenOne = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 1, required: 1)
        for bad in [contradictoryZeroWritten, contradictoryNonzero, contradictoryOverCap, consistentZero, unwrittenOne] {
            BloodMetricsBridge.filterValidHistoryHook = { _, _ in bad }
            #expect(throws: BloodMetricsBridgeError.self) {
                _ = try BloodMetricsBridge.filterValidHistoryChecked([bucket], cutoff: nil)
            }
            BloodMetricsBridge.filterValidHistoryHook = nil

            BloodMetricsBridge.mergePruneHistoryHook = { _, _ in bad }
            #expect(throws: BloodMetricsBridgeError.self) {
                _ = try BloodMetricsBridge.mergePruneHistoryChecked([bucket], cutoff: nil)
            }
            BloodMetricsBridge.mergePruneHistoryHook = nil

            BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in bad }
            #expect(throws: BloodMetricsBridgeError.self) {
                _ = try BloodMetricsBridge.pruneBatterySegmentsChecked([seg], retentionDays: 30, now: now)
            }
            BloodMetricsBridge.pruneBatterySegmentsHook = nil
        }

        for badJSON in [contradictoryZeroWritten, contradictoryNonzero, contradictoryOversizedJSON, contradictoryEmptyJSON] {
            BloodMetricsBridge.encodeHistoryJSONHook = { badJSON }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeHistoryJSON(HistoryStoreFile(buckets: [bucket]), label: "history.json")
            }
            BloodMetricsBridge.encodeHistoryJSONHook = nil

            BloodMetricsBridge.encodeBatteryJSONHook = { badJSON }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeBatteryJSON(BatteryStoreFile(segments: [seg], lastReading: nil), label: "battery.json")
            }
            BloodMetricsBridge.encodeBatteryJSONHook = nil

            BloodMetricsBridge.encodeIndexJSONHook = { badJSON }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.encodeIndexJSON(MetricsIndexFile(), label: "index.json")
            }
            BloodMetricsBridge.encodeIndexJSONHook = nil
        }

        // Short-buffer retry consistency: status=8 requesting 128 bytes followed by status=0 returning written=1, required=1 MUST fail!
        final class RetryStepCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let short128 = muffle_core_wire_WireResult(status: 8, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 0, required: 128)
        let shrunk1 = muffle_core_wire_WireResult(status: 0, detail: 0, pad0: 0, pad1: 0, pad2: 0, written: 1, required: 1)

        let hRetry = RetryStepCounter()
        BloodMetricsBridge.encodeHistoryJSONHook = { hRetry.next() == 1 ? short128 : shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.encodeHistoryJSON(HistoryStoreFile(buckets: [bucket]), label: "history.json")
        }
        BloodMetricsBridge.encodeHistoryJSONHook = nil

        let bRetry = RetryStepCounter()
        BloodMetricsBridge.encodeBatteryJSONHook = { bRetry.next() == 1 ? short128 : shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.encodeBatteryJSON(BatteryStoreFile(segments: [seg], lastReading: nil), label: "battery.json")
        }
        BloodMetricsBridge.encodeBatteryJSONHook = nil

        let iRetry = RetryStepCounter()
        BloodMetricsBridge.encodeIndexJSONHook = { iRetry.next() == 1 ? short128 : shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.encodeIndexJSON(MetricsIndexFile(), label: "index.json")
        }
        BloodMetricsBridge.encodeIndexJSONHook = nil

        // End-to-end proof: schedule BOTH genuine history AND genuine battery pending saves BEFORE injecting
        // contradictory counts, assert pendingSaveCount == 2, then verify sweep + shutdown flushes fail closed
        // and preserve BOTH original disk files byte-for-byte!
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seedStore = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:1B"
        let id = try seedStore.deviceID(forRawAddress: addr)
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
        ]))
        try seedStore.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: id)
        try seedStore.saveBattery(BatteryStoreFile(segments: [seg], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: now)), deviceID: id)
        let origHistBytes = try Data(contentsOf: seedStore.historyURL(for: id))
        let origBatBytes = try Data(contentsOf: seedStore.batteryURL(for: id))

        let liveStore = MetricsStore(baseDirectory: dir)
        let clock = FakeMetricsClock(now: now, monotonicSeconds: 5000, timeZone: utc)
        let audio = FakeCoreAudioBackend()
        let metrics = ListeningMetrics(store: liveStore, clock: clock, audioBackend: audio, saveDebounceDelay: .seconds(60), retentionSweepInterval: .zero)
        metrics.connect(address: addr)

        // Schedule genuine history pending save via active CoreAudio output + checkpoint
        let dashAddr = addr.replacingOccurrences(of: ":", with: "-")
        audio.devices = [
            CoreAudioDeviceInfo(id: 9, uid: "\(dashAddr):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        audio.processes = [
            CoreAudioProcessOutputInfo(id: 90, isRunningOutput: true, outputDeviceIDs: [9])
        ]
        audio.trigger(selector: kAudioHardwarePropertyDevices)
        await settleMainActor()
        clock.advanceBoth(seconds: 300)
        #expect(metrics.checkpointActiveHistory() >= 299.0)

        // Schedule genuine battery pending save BEFORE injecting hooks!
        metrics.sampleBattery(Battery(percent: 68, charging: false))
        #expect(liveStore.pendingSaveCount == 2)

        // Now inject contradictory successful (written=0, required=1) across filter/merge/prune!
        BloodMetricsBridge.filterValidHistoryHook = { _, _ in contradictoryZeroWritten }
        BloodMetricsBridge.mergePruneHistoryHook = { _, _ in contradictoryZeroWritten }
        BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in contradictoryZeroWritten }

        await metrics.enforceRetentionNow()
        #expect(metrics.storageError != nil)
        metrics.stop()

        // Both pending flushes failed closed; original disk files MUST survive byte-for-byte!
        #expect(liveStore.pendingSaveCount == 2)
        #expect(try Data(contentsOf: seedStore.historyURL(for: id)) == origHistBytes)
        #expect(try Data(contentsOf: seedStore.batteryURL(for: id)) == origBatBytes)
        resetBridgeHooks()

        // Also test consistent zero (status=0, written=0, required=0) AND unwritten in-range (status=0, written=1, required=1)
        // against fresh history & battery fixtures end-to-end: memory, disk bytes, and pending saves MUST survive
        // sweep AND shutdown without authorizing automatic deletion (A-S3-26)!
        for badConsistent in [consistentZero, unwrittenOne] {
            let dirC = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirC) }
            let sStore = MetricsStore(baseDirectory: dirC)
            let cID = try sStore.deviceID(forRawAddress: addr)
            try sStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: cID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try sStore.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: cID)
            try sStore.saveBattery(BatteryStoreFile(segments: [seg], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: now)), deviceID: cID)
            let cOrigHist = try Data(contentsOf: sStore.historyURL(for: cID))
            let cOrigBat = try Data(contentsOf: sStore.batteryURL(for: cID))

            let cLiveStore = MetricsStore(baseDirectory: dirC)
            let cClock = FakeMetricsClock(now: now, monotonicSeconds: 5500, timeZone: utc)
            let cAudio = FakeCoreAudioBackend()
            let cMetrics = ListeningMetrics(store: cLiveStore, clock: cClock, audioBackend: cAudio, saveDebounceDelay: .seconds(60), retentionSweepInterval: .zero)
            cMetrics.connect(address: addr)

            cAudio.devices = [
                CoreAudioDeviceInfo(id: 12, uid: "\(dashAddr):output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
            ]
            cAudio.processes = [
                CoreAudioProcessOutputInfo(id: 120, isRunningOutput: true, outputDeviceIDs: [12])
            ]
            cAudio.trigger(selector: kAudioHardwarePropertyDevices)
            await settleMainActor()
            cClock.advanceBoth(seconds: 240)
            #expect(cMetrics.checkpointActiveHistory() >= 239.0)
            cMetrics.sampleBattery(Battery(percent: 67, charging: false))
            #expect(cLiveStore.pendingSaveCount == 2)

            BloodMetricsBridge.filterValidHistoryHook = { _, _ in badConsistent }
            BloodMetricsBridge.mergePruneHistoryHook = { _, _ in badConsistent }
            BloodMetricsBridge.pruneBatterySegmentsHook = { _, _, _ in badConsistent }

            await cMetrics.enforceRetentionNow()
            #expect(cMetrics.storageError != nil)
            // Memory records MUST survive intact!
            #expect(cMetrics.historySummary(for: .week, deviceID: cID).totalSeconds >= 2000.0)
            cMetrics.stop()

            // Pending saves were not falsely flushed/deleted and disk bytes survive byte-for-byte!
            #expect(cLiveStore.pendingSaveCount == 2)
            #expect(try Data(contentsOf: sStore.historyURL(for: cID)) == cOrigHist)
            #expect(try Data(contentsOf: sStore.batteryURL(for: cID)) == cOrigBat)
            resetBridgeHooks()
        }

        // Internally consistent counts (status=0, written=1, required=1) leaving an invalid zero-filled payload
        // MUST fail schema validation as a retryable `.writeFailed` and preserve existing files byte-for-byte (A-S3-25)!
        let origIdxBytes = try Data(contentsOf: dir.appendingPathComponent("index.json"))
        let checkStore = MetricsStore(baseDirectory: dir)
        _ = try checkStore.loadIndex()
        _ = try checkStore.loadHistory(deviceID: id)
        _ = try checkStore.loadBattery(deviceID: id)

        BloodMetricsBridge.encodeIndexJSONHook = { shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            try checkStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 9, devices: []))
        }
        BloodMetricsBridge.encodeIndexJSONHook = nil
        #expect(checkStore.protectionError(for: .index) == nil)
        #expect(try Data(contentsOf: dir.appendingPathComponent("index.json")) == origIdxBytes)

        BloodMetricsBridge.encodeHistoryJSONHook = { shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            try checkStore.saveHistory(HistoryStoreFile(buckets: []), deviceID: id)
        }
        BloodMetricsBridge.encodeHistoryJSONHook = nil
        #expect(checkStore.protectionError(for: .history(deviceID: id)) == nil)
        #expect(try Data(contentsOf: seedStore.historyURL(for: id)) == origHistBytes)

        BloodMetricsBridge.encodeBatteryJSONHook = { shrunk1 }
        #expect(throws: MetricsStoreError.self) {
            try checkStore.saveBattery(BatteryStoreFile(segments: [], lastReading: nil), deviceID: id)
        }
        BloodMetricsBridge.encodeBatteryJSONHook = nil
        #expect(checkStore.protectionError(for: .battery(deviceID: id)) == nil)
        #expect(try Data(contentsOf: seedStore.batteryURL(for: id)) == origBatBytes)

        // Retry after clearing faulty encoder hook succeeds cleanly without false protection!
        try checkStore.saveBattery(BatteryStoreFile(segments: [seg], lastReading: BatteryReadingRecord(percent: 66, charging: false, recordedAt: now)), deviceID: id)
        #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 66)

        // Syntactically valid JSON with wrong schema version or mismatched payload content is also rejected!
        #expect(throws: MetricsStoreError.self) {
            try BloodMetricsBridge.validateEncodedHistoryJSON(
                Data(#"{"schemaVersion":99,"buckets":[]}"#.utf8),
                expected: HistoryStoreFile(buckets: [bucket]),
                label: "history.json"
            )
        }
        #expect(throws: MetricsStoreError.self) {
            try BloodMetricsBridge.validateEncodedBatteryJSON(
                Data(#"{"schemaVersion":1,"segments":[]}"#.utf8),
                expected: BatteryStoreFile(segments: [seg], lastReading: nil),
                label: "battery.json"
            )
        }
        #expect(throws: MetricsStoreError.self) {
            try BloodMetricsBridge.validateEncodedIndexJSON(
                Data(#"{"schemaVersion":1,"nextAliasNumber":1,"devices":[]}"#.utf8),
                expected: MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: []),
                label: "index.json"
            )
        }

        // Faulty successful zero-count (status=0, count=0) AND unwritten-record (status=0, count=1) decoder
        // outputs against populated fixtures MUST fail closed without establishing trust or erasing existing
        // devices, opt-ins, receipts, history, or battery records across connect, retention, and shutdown (A-S3-31)!
        let emptyDecodeRes = muffle_core_metrics_JsonCodecResult(
            status: 0, found_version: 1, count: 0, required_bytes: 0, next_alias_number: 1,
            last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )
        let unwrittenDecodeRes = muffle_core_metrics_JsonCodecResult(
            status: 0, found_version: 1, count: 1, required_bytes: 0, next_alias_number: 1,
            last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )
        for badDec in [emptyDecodeRes, unwrittenDecodeRes] {
            let decDir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: decDir) }
            let dSeed = MetricsStore(baseDirectory: decDir)
            let dID = try dSeed.deviceID(forRawAddress: addr)
            let otherID = try dSeed.deviceID(forRawAddress: "AA:BB:CC:DD:EE:99")
            try dSeed.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
                MetricsDeviceRecord(id: dID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: true, createdAt: now, lastSeenAt: now),
                MetricsDeviceRecord(id: otherID, alias: "ULT", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
            ]))
            try dSeed.saveHistory(HistoryStoreFile(buckets: [bucket]), deviceID: dID)
            try dSeed.saveBattery(BatteryStoreFile(segments: [seg], lastReading: BatteryReadingRecord(percent: 70, charging: false, recordedAt: now)), deviceID: dID)
            let origDIdx = try Data(contentsOf: decDir.appendingPathComponent("index.json"))
            let origDHist = try Data(contentsOf: dSeed.historyURL(for: dID))
            let origDBat = try Data(contentsOf: dSeed.batteryURL(for: dID))

            // 1) Direct bridge decoder checks fail closed on populated JSON for all 3 codecs!
            BloodMetricsBridge.decodeIndexJSONHook = { _, _ in badDec }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.decodeIndexJSON(origDIdx, label: "index.json", supportedVersion: 1)
            }
            BloodMetricsBridge.decodeIndexJSONHook = nil

            BloodMetricsBridge.decodeHistoryJSONHook = { _ in badDec }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.decodeHistoryJSON(origDHist, label: "history.json", supportedVersion: 1)
            }
            BloodMetricsBridge.decodeHistoryJSONHook = nil

            BloodMetricsBridge.decodeBatteryJSONHook = { _ in badDec }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.decodeBatteryJSON(origDBat, label: "battery.json", supportedVersion: 1)
            }
            BloodMetricsBridge.decodeBatteryJSONHook = nil

            // 2) End-to-end ListeningMetrics: faulty index decode on startup MUST protect index.json across connect, sweep, and shutdown!
            BloodMetricsBridge.decodeIndexJSONHook = { _, _ in badDec }
            let dLive = MetricsStore(baseDirectory: decDir)
            let dMetrics = ListeningMetrics(store: dLive, clock: FakeMetricsClock(now: now, monotonicSeconds: 8000, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            dMetrics.connect(address: addr)
            dMetrics.sampleBattery(Battery(percent: 65, charging: false))
            await dMetrics.enforceRetentionNow()
            dMetrics.stop()
            BloodMetricsBridge.decodeIndexJSONHook = nil

            #expect(dLive.protectionError(for: .index) != nil)
            #expect(try Data(contentsOf: decDir.appendingPathComponent("index.json")) == origDIdx)
            #expect(try Data(contentsOf: dSeed.historyURL(for: dID)) == origDHist)
            #expect(try Data(contentsOf: dSeed.batteryURL(for: dID)) == origDBat)

            // 3) End-to-end ListeningMetrics: faulty history & battery decode on connect MUST protect both files across sweep and shutdown!
            BloodMetricsBridge.decodeHistoryJSONHook = { _ in badDec }
            BloodMetricsBridge.decodeBatteryJSONHook = { _ in badDec }
            let dLive2 = MetricsStore(baseDirectory: decDir)
            let dMetrics2 = ListeningMetrics(store: dLive2, clock: FakeMetricsClock(now: now, monotonicSeconds: 8200, timeZone: utc), audioBackend: FakeCoreAudioBackend(), retentionSweepInterval: .zero)
            dMetrics2.connect(address: addr)
            dMetrics2.sampleBattery(Battery(percent: 62, charging: false))
            await dMetrics2.enforceRetentionNow()
            dMetrics2.stop()
            BloodMetricsBridge.decodeHistoryJSONHook = nil
            BloodMetricsBridge.decodeBatteryJSONHook = nil

            #expect(dLive2.protectionError(for: .history(deviceID: dID)) != nil)
            #expect(dLive2.protectionError(for: .battery(deviceID: dID)) != nil)
            #expect(try Data(contentsOf: decDir.appendingPathComponent("index.json")) == origDIdx)
            #expect(try Data(contentsOf: dSeed.historyURL(for: dID)) == origDHist)
            #expect(try Data(contentsOf: dSeed.batteryURL(for: dID)) == origDBat)
        }
    }

    // MARK: - 18. Blood Scene CRUD Planner Parity (Create, Update, Delete, Missing ID, A-S3-33)

    @Test("SceneLibrary create, update, delete, and missing-ID mutations route through Blood CRUD planner (A-S3-33)")
    func sceneLibraryBloodCRUDParity() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Scenes-v1.json")
        let lib = SceneLibrary(file: file)
        #expect(lib.scenes.count == 3)

        // Create (append)
        let created = ListeningScene(name: "Deep Work", glyph: .focus, pinned: false, mode: .noiseCancelling, preset: 0x31, dsee: true)
        let afterCreate = try #require(lib.upserting(created))
        #expect(afterCreate.count == 4)
        #expect(afterCreate.last == created)
        #expect(lib.save(afterCreate))

        // Update (replace in-place at exact index)
        var edited = created
        edited.name = "Focus Max"
        edited.dsee = false
        let afterUpdate = try #require(lib.upserting(edited))
        #expect(afterUpdate.count == 4)
        #expect(afterUpdate[3] == edited)
        #expect(lib.save(afterUpdate))

        // Missing-ID delete fails closed (`nil`)
        #expect(lib.deleting(id: UUID()) == nil)

        // Delete existing by ID
        let afterDelete = try #require(lib.deleting(id: edited.id))
        #expect(afterDelete.count == 3)
        #expect(!afterDelete.contains(where: { $0.id == edited.id }))
        #expect(lib.save(afterDelete))

        // Reload from disk verifies persisted parity
        let reloaded = SceneLibrary(file: file)
        #expect(reloaded.scenes == afterDelete)
    }

    // MARK: - 19. Round 14 Persistence & Recovery Hardening Proofs (A-S3-38, A-S3-42, A-S3-45, A-S3-46, N-S3-R13-01..03)

    private nonisolated static func callRealBloodHistoryDecode(
        _ bytes: [UInt8],
        into buf: inout [muffle_core_metrics_CHourBucket]
    ) throws -> muffle_core_metrics_JsonCodecResult {
        let zeroBucket = muffle_core_metrics_CHourBucket(
            year: 0, month: 0, day: 0, hour: 0, utc_offset: 0, seconds: 0
        )
        return try BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
            try BloodRuntime.withNonNullBufferOutput(&buf, default: zeroBucket) { outPtr, outLen in
                try BloodRuntime.call {
                    muffle_metrics_decode_history_json(
                        inPtr, inLen, Int32(HistoryStoreFile.currentSchemaVersion), outPtr, outLen
                    )
                }
            }
        }
    }

    private nonisolated static func callRealBloodIndexDecode(
        _ bytes: [UInt8],
        recs: inout [muffle_core_metrics_CDeviceRecordMeta],
        strs: inout [UInt8]
    ) throws -> muffle_core_metrics_JsonCodecResult {
        let zeroMeta = muffle_core_metrics_CDeviceRecordMeta(
            history_enabled: 0, history_paused: 0, battery_enabled: 0, battery_paused: 0,
            notice_state: 0, pad0: 0, pad1: 0, pad2: 0,
            created_ref: 0, last_seen_ref: 0,
            id_offset: 0, id_len: 0, alias_offset: 0, alias_len: 0
        )
        return try BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
            try BloodRuntime.withNonNullBufferOutput(&recs, default: zeroMeta) { rPtr, rLen in
                try BloodRuntime.withNonNullOutput(&strs) { sPtr, sLen in
                    try BloodRuntime.call {
                        muffle_metrics_decode_index_json(
                            inPtr, inLen, Int32(MetricsIndexFile.currentSchemaVersion),
                            rPtr, rLen, sPtr, sLen
                        )
                    }
                }
            }
        }
    }

    @Test("K3b: Mid-decode canonical loss during final cleanup and recovery preserves original A and blocks calibration claim (A-S3-38, N-S3-R13-02)")
    func midDecodeCanonicalLossPreservesOriginalAndBlocksClaim() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let extBucket = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let extHistBytes = try BloodMetricsBridge.encodeHistoryJSON(HistoryStoreFile(buckets: [extBucket]), label: "history.json")
        let altIndexBytes = try BloodMetricsBridge.encodeIndexJSON(
            MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 99, devices: []), label: "index.json"
        )
        let accurateRuns = (0..<5).map { idx in
            DischargeSegment(
                recordedAt: now.addingTimeInterval(Double(-5 + idx) * 3600),
                durationSeconds: 3600, dropPercent: 10,
                calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
            )
        }

        let mutateCanonical: @Sendable (URL, String, Data) -> Void = { url, mode, replacement in
            switch mode {
            case "remove":
                try? FileManager.default.removeItem(at: url)
            case "corrupt":
                try? Data("{corrupt".utf8).write(to: url, options: .atomic)
            default:
                try? replacement.write(to: url, options: .atomic)
            }
        }

        for mode in ["remove", "corrupt", "unrelatedValid"] {
            // 1) Final cleanup of `saveHistory`: canonical B mutates DURING a genuine valid Blood decode!
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-middecode-cleanup-\(mode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)

                store.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == url else { return }
                    let liveBytes = Array((try? Data(contentsOf: url)) ?? Data())
                    BloodMetricsBridge.decodeHistoryJSONHook = { outBuf in
                        BloodMetricsBridge.decodeHistoryJSONHook = nil
                        let res = try Self.callRealBloodHistoryDecode(liveBytes, into: &outBuf)
                        mutateCanonical(url, mode, extHistBytes)
                        return res
                    }
                }
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }
                store.afterFinalCleanupDigestHook = nil
                BloodMetricsBridge.decodeHistoryJSONHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
            }

            // 2) Final cleanup of `claimCalibrationNotice`: canonical `index.json` mutates DURING a valid Blood decode!
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let seedStore = MetricsStore(baseDirectory: dir)
                let addr = "AA:BB:CC:DD:EE:48"
                let id = try seedStore.deviceID(forRawAddress: addr)
                try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)
                let idxURL = dir.appendingPathComponent("index.json")

                let liveStore = MetricsStore(baseDirectory: dir)
                let metrics = ListeningMetrics(
                    store: liveStore,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9700, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    retentionSweepInterval: .zero
                )
                metrics.connect(address: addr)
                metrics.sampleBattery(Battery(percent: 65, charging: false))
                let origIdxA = try Data(contentsOf: idxURL)

                liveStore.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == idxURL else { return }
                    let liveBytes = Array((try? Data(contentsOf: idxURL)) ?? Data())
                    BloodMetricsBridge.decodeIndexJSONHook = { rBuf, sBuf in
                        BloodMetricsBridge.decodeIndexJSONHook = nil
                        let res = try Self.callRealBloodIndexDecode(liveBytes, recs: &rBuf, strs: &sBuf)
                        mutateCanonical(idxURL, mode, altIndexBytes)
                        return res
                    }
                }
                let claimed = metrics.claimCalibrationNotice(for: id)
                liveStore.afterFinalCleanupDigestHook = nil
                BloodMetricsBridge.decodeIndexJSONHook = nil
                #expect(claimed == false)
                #expect(metrics.storageError != nil)
                #expect(liveStore.protectionError(for: .index) != nil)
                metrics.stop()

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: dir.appendingPathComponent(conflicts[0])) == origIdxA)
            }

            // 3) Recovery (`pruneFilesOnDisk`) after `.afterSwapBeforeUnlink`: canonical B mutates DURING valid Blood decode!
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-middecode-recovery-\(mode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)

                store.interruptAtStage = .afterSwapBeforeUnlink
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                }
                store.interruptAtStage = nil

                let liveBytes = Array(try Data(contentsOf: url))
                let reopened = MetricsStore(baseDirectory: dir)
                BloodMetricsBridge.decodeHistoryJSONHook = { outBuf in
                    BloodMetricsBridge.decodeHistoryJSONHook = nil
                    let res = try Self.callRealBloodHistoryDecode(liveBytes, into: &outBuf)
                    mutateCanonical(url, mode, extHistBytes)
                    return res
                }
                let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                BloodMetricsBridge.decodeHistoryJSONHook = nil
                #expect(!sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)

                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
            }
        }
    }

    @Test("K6: Late transient decoder failure during final cleanup and recovery stays retryable without poisoning index protection (A-S3-46)")
    func lateTransientDecoderFailureStaysRetryable() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let accurateRuns = (0..<5).map { idx in
            DischargeSegment(
                recordedAt: now.addingTimeInterval(Double(-5 + idx) * 3600),
                durationSeconds: 3600, dropPercent: 10,
                calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
            )
        }
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )

        // 1) Late transient decoder failure during `claimCalibrationNotice` final cleanup:
        //    receipt returns `true` once, `.index` stays unprotected, leftover `.swap.tmp` stays unsealed,
        //    and a subsequent opt-out write succeeds and resolves `.swap.tmp` cleanly!
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seedStore = MetricsStore(baseDirectory: dir)
        let addr = "AA:BB:CC:DD:EE:46"
        let id = try seedStore.deviceID(forRawAddress: addr)
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
        ]))
        try seedStore.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)
        let idxURL = dir.appendingPathComponent("index.json")

        let liveStore = MetricsStore(baseDirectory: dir)
        let metrics = ListeningMetrics(
            store: liveStore,
            clock: FakeMetricsClock(now: now, monotonicSeconds: 9800, timeZone: utc),
            audioBackend: FakeCoreAudioBackend(),
            retentionSweepInterval: .zero
        )
        metrics.connect(address: addr)
        metrics.sampleBattery(Battery(percent: 65, charging: false))

        liveStore.afterFinalCleanupDigestHook = { targetURL, _ in
            guard targetURL == idxURL else { return }
            BloodMetricsBridge.decodeIndexJSONHook = { _, _ in
                BloodMetricsBridge.decodeIndexJSONHook = nil
                return transientDecodeErr
            }
        }
        #expect(metrics.claimCalibrationNotice(for: id) == true)
        liveStore.afterFinalCleanupDigestHook = nil
        BloodMetricsBridge.decodeIndexJSONHook = nil

        #expect(metrics.storageError != nil)
        #expect(liveStore.protectionError(for: .index) == nil)
        #expect(metrics.claimCalibrationNotice(for: id) == false)
        let midEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(midEntries.contains { $0.hasPrefix(".index.json.") && $0.hasSuffix(".swap.tmp") })
        #expect(!midEntries.contains { $0.hasSuffix(".conflict.stage.tmp") })

        // Subsequent opt-out writes succeed cleanly and resolve the leftover `.swap.tmp`!
        metrics.setBatteryEnabled(false, for: id)
        metrics.setHistoryEnabled(false, for: id)
        #expect(liveStore.protectionError(for: .index) == nil)
        metrics.stop()

        let postEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!postEntries.contains { $0.hasPrefix(".index.json.") && $0.hasSuffix(".swap.tmp") })
        #expect(!postEntries.contains { $0.hasSuffix(".conflict.stage.tmp") })

        let reloadedIdx = try MetricsStore(baseDirectory: dir).loadIndex()
        let reloadedDev = try #require(reloadedIdx.devices.first(where: { $0.id == id }))
        #expect(reloadedDev.calibrationNoticeShown == true)
        #expect(reloadedDev.batteryEnabled == false)
        #expect(reloadedDev.historyEnabled == false)

        // 2) Transient decoder failure during `pruneFilesOnDisk` recovery also leaves `.swap.tmp` unsealed
        //    with `protectionError == nil`, and a healthy retry sweep cleans it up completely!
        let dirRec = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dirRec) }
        let recStore = MetricsStore(baseDirectory: dirRec)
        let recID = "dev-transient-recovery"
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        try recStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: recID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
        ]))
        try recStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: recID)
        recStore.failNextCleanupUnlink = true
        try recStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: recID)
        let recDevDir = recStore.historyURL(for: recID).deletingLastPathComponent()

        let reopenedRec = MetricsStore(baseDirectory: dirRec)
        BloodMetricsBridge.decodeHistoryJSONHook = { _ in
            BloodMetricsBridge.decodeHistoryJSONHook = nil
            return transientDecodeErr
        }
        let failedSweep = await reopenedRec.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        BloodMetricsBridge.decodeHistoryJSONHook = nil
        #expect(!failedSweep.errors.isEmpty)
        #expect(reopenedRec.protectionError(for: .history(deviceID: recID)) == nil)
        let recMid = try FileManager.default.contentsOfDirectory(atPath: recDevDir.path)
        #expect(recMid.contains { $0.hasSuffix(".swap.tmp") })
        #expect(!recMid.contains { $0.hasSuffix(".conflict.stage.tmp") })

        let cleanSweep = await reopenedRec.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
        #expect(cleanSweep.errors.isEmpty)
        #expect(reopenedRec.protectionError(for: .history(deviceID: recID)) == nil)
        let recPost = try FileManager.default.contentsOfDirectory(atPath: recDevDir.path)
        #expect(!recPost.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
        #expect(try MetricsStore(baseDirectory: dirRec).loadHistory(deviceID: recID).buckets == [b2])
    }

    @Test("D4: Leftover automatic removal staging resolves cleanly before fresh creation, sweep, and shutdown (A-S3-45, N-S3-R13-01)")
    func leftoverAutoRemovalStagingResolvesBeforeCreation() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-1800), durationSeconds: 1800, dropPercent: 5)

        // Test BOTH history.json and battery.json, in BOTH same-session and reopened-store sequences!
        for fileKind in ["history", "battery"] {
            for reopenBeforeCreate in [false, true] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let addr = "AA:BB:CC:DD:EE:45"
                let id = try store.deviceID(forRawAddress: addr)
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: nil), deviceID: id)
                let targetURL = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
                let devDir = targetURL.deletingLastPathComponent()

                // Automatic empty removal with `failNextOwnedRename = true` leaves verified `.remove.tmp` on disk!
                store.failNextOwnedRename = true
                if fileKind == "history" {
                    let gen = store.currentGeneration(for: .history(deviceID: id))
                    try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                    #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                } else {
                    let gen = store.currentGeneration(for: .battery(deviceID: id))
                    try store.persistBatterySync(BatteryStoreFile(segments: [], lastReading: nil), deviceID: id, generation: gen, removeIfEmpty: true)
                    #expect(store.protectionError(for: .battery(deviceID: id)) == nil)
                }
                #expect(!FileManager.default.fileExists(atPath: targetURL.path))
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".remove.tmp") })

                let activeStore = reopenBeforeCreate ? MetricsStore(baseDirectory: dir) : store

                // Transient cleanup unlink failure during pre-creation `.remove.tmp` resolution stays retryable
                // (`.writeFailed`, `protectionError == nil`, canonical not created, `.remove.tmp` preserved)!
                activeStore.failNextCleanupUnlink = true
                do {
                    if fileKind == "history" {
                        try activeStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    } else {
                        try activeStore.saveBattery(BatteryStoreFile(segments: [seg2], lastReading: nil), deviceID: id)
                    }
                    Issue.record("Expected retryable cleanup error")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                }
                let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)
                #expect(activeStore.protectionError(for: kind) == nil)
                #expect(!FileManager.default.fileExists(atPath: targetURL.path))
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".remove.tmp") })

                // Fresh creation BEFORE any sweep resolves `.remove.tmp` cleanly and publishes fresh data!
                if fileKind == "history" {
                    try activeStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                } else {
                    try activeStore.saveBattery(BatteryStoreFile(segments: [seg2], lastReading: nil), deviceID: id)
                }
                #expect(activeStore.protectionError(for: kind) == nil)
                let postCreateEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!postCreateEntries.contains { $0.hasSuffix(".remove.tmp") || $0.hasSuffix(".conflict.stage.tmp") })

                // Subsequent retention sweep + fresh observation + clean shutdown preserve all fresh data with zero conflicts!
                let sweep = await activeStore.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(sweep.errors.isEmpty)
                #expect(activeStore.protectionError(for: kind) == nil)

                let metrics = ListeningMetrics(
                    store: activeStore,
                    clock: FakeMetricsClock(now: now, monotonicSeconds: 9900, timeZone: utc),
                    audioBackend: FakeCoreAudioBackend(),
                    saveDebounceDelay: .seconds(60),
                    retentionSweepInterval: .zero
                )
                metrics.connect(address: addr)
                if fileKind == "history" {
                    try activeStore.saveHistory(HistoryStoreFile(buckets: [b2, b3]), deviceID: id)
                } else {
                    metrics.sampleBattery(Battery(percent: 68, charging: false))
                }
                metrics.stop()

                #expect(activeStore.protectionError(for: kind) == nil)
                if fileKind == "history" {
                    #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2, b3])
                } else {
                    let loaded = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
                    #expect(loaded.segments.count == 1)
                    #expect(loaded.lastReading?.percent == 68)
                }
            }
        }

        // Control: externally modified `.remove.tmp` before creation fails closed, seals `.conflict.stage.tmp`, and protects!
        let dirTamper = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dirTamper) }
        let tStore = MetricsStore(baseDirectory: dirTamper)
        let tID = "dev-remove-tmp-tampered"
        try tStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
            MetricsDeviceRecord(id: tID, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
        ]))
        try tStore.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: tID)
        let tURL = tStore.historyURL(for: tID)
        let tDevDir = tURL.deletingLastPathComponent()
        tStore.failNextOwnedRename = true
        let tGen = tStore.currentGeneration(for: .history(deviceID: tID))
        try tStore.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: tID, generation: tGen, removeIfEmpty: true)
        let remName = try #require(try FileManager.default.contentsOfDirectory(atPath: tDevDir.path).first { $0.hasSuffix(".remove.tmp") })
        let tamperedBytes = Data("{\"tampered\":true}".utf8)
        let tFD = open(tDevDir.appendingPathComponent(remName).path, O_RDWR)
        try #require(tFD >= 0)
        #expect(ftruncate(tFD, 0) == 0)
        #expect(lseek(tFD, 0, SEEK_SET) == 0)
        _ = tamperedBytes.withUnsafeBytes { raw in write(tFD, raw.baseAddress!, raw.count) }
        close(tFD)

        do {
            try tStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: tID)
            Issue.record("Expected integrity failure on tampered .remove.tmp")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }
        #expect(tStore.protectionError(for: .history(deviceID: tID)) != nil)
        #expect(!FileManager.default.fileExists(atPath: tURL.path))
        let tConflicts = try FileManager.default.contentsOfDirectory(atPath: tDevDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
        #expect(tConflicts.count == 1)
        #expect(try Data(contentsOf: tDevDir.appendingPathComponent(tConflicts[0])) == tamperedBytes)
    }

    @Test("M5: Blocked rollback/restore conflict-seal failures propagate explicitly and identical-bytes fchmod rollback stays retryable (A-S3-42, N-S3-R13-03)")
    func rollbackConflictSealErrorsAndIdenticalBytesChmodRollback() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let extA = try BloodMetricsBridge.encodeHistoryJSON(
            HistoryStoreFile(buckets: [HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 13, utcOffsetSeconds: 0), seconds: 1111)]),
            label: "history.json"
        )
        let extB = try BloodMetricsBridge.encodeHistoryJSON(
            HistoryStoreFile(buckets: [HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 14, utcOffsetSeconds: 0), seconds: 2222)]),
            label: "history.json"
        )

        // M5a. Blocked replacement rollback with `failNextConflictRename = true`:
        //      error surfaces `"conflict seal failed"`, sets integrity protection, and preserves both payloads across reopen + sweep!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-rollback-seal-fail"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    try? extA.write(to: url, options: .atomic)
                }
            }
            store.beforeRollbackCheckHook = { u in
                guard u == url else { return }
                try? extB.write(to: url, options: .atomic)
            }
            store.failNextConflictRename = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected rollback conflict-seal failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            store.beforeCommitHook = nil
            store.beforeRollbackCheckHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(try Data(contentsOf: url) == extB)

            // Reopen + sweep preserves `extA` byte-for-byte in `.conflict.stage.tmp` and keeps `extB` intact at `history.json`!
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(try Data(contentsOf: url) == extB)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == extA)
        }

        // M5b. Blocked automatic-removal restoration with `failNextConflictRename = true`:
        //      error surfaces `"conflict seal failed"`, sets integrity protection, and preserves both payloads across reopen + sweep!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-remove-restore-seal-fail"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            store.beforeCommitHook = { action in
                if case .remove(let u) = action, u == url {
                    try? extA.write(to: url, options: .atomic)
                }
            }
            store.beforeRemoveRollbackHook = { u in
                guard u == url else { return }
                try? extB.write(to: url, options: .atomic)
            }
            store.failNextConflictRename = true
            do {
                let gen = store.currentGeneration(for: .history(deviceID: id))
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected remove-restore conflict-seal failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            store.beforeCommitHook = nil
            store.beforeRemoveRollbackHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(try Data(contentsOf: url) == extB)

            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(try Data(contentsOf: url) == extB)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == extA)
        }

        // M5c. Identical-bytes `fchmod` failure rollback (`b1 -> b1` on a loose `0644` file):
        //      returns retryable `.writeFailed` (`isIntegrityFailure == false`) with `protectionError == nil`,
        //      and immediate retry succeeds cleanly with `0600` permissions (N-S3-R13-03)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-identical-fchmod-rollback"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origBytes = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.failNextDisplacedChmod = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable fchmod failure on identical-bytes save")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origBytes)

            // Retry succeeds cleanly and tightens permissions to 0600!
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            var st = stat()
            #expect(lstat(url.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o600)
            let entries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!entries.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") || $0.hasSuffix(".owned.tmp") })
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b1])
        }
    }

    // MARK: - 20. Round 15 Persistence & Recovery Hardening Proofs (A-S3-47, A-S3-46, A-S3-42, A-S3-48, N-S3-R14-01..03)

    @Test("R15-1: Identical-bytes rollback and failed-swap cleanup preserve last good copy on canonical loss or corruption (A-S3-47)")
    func rollbackAndFailedSwapPreserveLastGoodCopy() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        // 1) Identical-bytes rollback (`b1 -> b1` on 0644 with `failNextDisplacedChmod = true`):
        //    canonical removal or corruption during `afterFinalCleanupDigestHook` inside rollback MUST NOT
        //    unlink the last good staging copy; reopen + sweep preserves exact `b1` byte-for-byte!
        for lossMode in ["remove", "corrupt"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-rollback-loss-\(lossMode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.failNextDisplacedChmod = true
            store.afterFinalCleanupDigestHook = { targetURL, _ in
                guard targetURL == url else { return }
                if lossMode == "remove" {
                    try? FileManager.default.removeItem(at: url)
                } else {
                    try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                }
            }
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected integrity failure when canonical lost during rollback cleanup")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.afterFinalCleanupDigestHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
        }

        // 2) Failed `RENAME_SWAP` cleanup: BOTH real `ENOENT` disappearance before swap AND simulated `EIO`
        //    swap failure with canonical removal/corruption during `afterFinalCleanupDigestHook` MUST preserve
        //    staging `b1` across reopen + sweep, while intact canonical control cleans up retryably!
        for failMode in ["enoent", "eioRemove", "eioCorrupt"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-failedswap-\(failMode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)

            if failMode == "enoent" {
                store.beforeCommitHook = { action in
                    if case .replace(let u) = action, u == url {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            } else {
                store.failNextCommitSwap = true
                store.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == url else { return }
                    if failMode == "eioRemove" {
                        try? FileManager.default.removeItem(at: url)
                    } else {
                        try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                    }
                }
            }
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected integrity failure on failed swap with missing/corrupt canonical")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeCommitHook = nil
            store.afterFinalCleanupDigestHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
        }

        // Control: simulated failed swap with intact canonical `b1` unlinks staging cleanly and stays retryable!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-failedswap-intact"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)

            store.failNextCommitSwap = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable writeFailed on simulated swap failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origB1)
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
        }
    }

    @Test("R15-2: Explicit clear aborts retryably on transient decoder failure with post-swap residue and clears cleanly on retry (A-S3-46, N-S3-R14-01)")
    func explicitClearAbortsRetryablyOnTransientDecoderError() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )

        for fileKind in ["history", "battery"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:47"
            let id = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: nil), deviceID: id)

            // Create legitimate post-swap `.swap.tmp(A, B)` residue via transient cleanup unlink failure.
            store.failNextCleanupUnlink = true
            if fileKind == "history" {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            } else {
                try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: BatteryReadingRecord(percent: 75, charging: false, recordedAt: now)), deviceID: id)
            }
            let targetURL = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
            let devDir = targetURL.deletingLastPathComponent()
            let canonicalBeforeClear = try Data(contentsOf: targetURL)
            let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") })

            let metrics = ListeningMetrics(
                store: store,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 9950, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)

            // One-shot transient Blood decoder failure during explicit clear MUST abort BEFORE canonical deletion!
            if fileKind == "history" {
                BloodMetricsBridge.decodeHistoryJSONHook = { _ in
                    BloodMetricsBridge.decodeHistoryJSONHook = nil
                    return transientDecodeErr
                }
                metrics.clearHistory(for: id)
                BloodMetricsBridge.decodeHistoryJSONHook = nil
            } else {
                BloodMetricsBridge.decodeBatteryJSONHook = { _ in
                    BloodMetricsBridge.decodeBatteryJSONHook = nil
                    return transientDecodeErr
                }
                metrics.clearBattery(for: id)
                BloodMetricsBridge.decodeBatteryJSONHook = nil
            }

            #expect(metrics.storageError != nil)
            #expect(store.protectionError(for: kind) == nil)
            #expect(try Data(contentsOf: targetURL) == canonicalBeforeClear)
            let midEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(midEntries.contains { $0.hasSuffix(".swap.tmp") })
            #expect(!midEntries.contains { $0.hasSuffix(".conflict.stage.tmp") })

            // Immediate healthy retry clears BOTH canonical file and `.swap.tmp` with ZERO false protection or residue!
            if fileKind == "history" {
                metrics.clearHistory(for: id)
            } else {
                metrics.clearBattery(for: id)
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(!FileManager.default.fileExists(atPath: targetURL.path))
            let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            let filePrefix = fileKind == "history" ? ".history.json." : ".battery.json."
            #expect(!postEntries.contains { $0.hasPrefix(filePrefix) })

            // Fresh post-clear writes succeed cleanly!
            if fileKind == "history" {
                try store.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: id)
                #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b3])
            } else {
                try store.saveBattery(BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 66, charging: false, recordedAt: now)), deviceID: id)
                #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 66)
            }
            metrics.stop()
        }
    }

    @Test("R15-3: Multi-item staging resolution prioritizes integrity failures over retryable warnings (N-S3-R14-02)")
    func multiItemStagingPrioritizesIntegrityFailures() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )
        let tamperedBytes = Data("{\"tampered\":true}".utf8)

        // Test BOTH `saveHistory` and `clearHistory` when a sibling tampered `.swap.tmp` coexists with a
        // valid `.swap.tmp` that hits a transient `.decoderFailed` warning: integrity failure MUST win and
        // `protectedFiles` MUST stay armed (never wiped by the retryable warning)!
        for op in ["save", "clear", "sweep"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-multi-stage-\(op)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            store.failNextCleanupUnlink = true
            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".swap.tmp") })
            // Plant a second syntactically valid `.swap.tmp` with tampered contents (distinct UUID so BOTH
            // orderings relative to `readdir` are covered by placing one UUID before and one after!).
            let parts = validSwap.split(separator: ".")
            // .history.json.<UUID>.<expectedHex>.<newHex>.swap.tmp -> parts: ["history", "json", UUID, expHex, newHex, "swap", "tmp"]
            let expHex = String(parts[3])
            let newHex = String(parts[4])
            let tamperedSwapLow = ".history.json.00000000-0000-0000-0000-000000000001.\(expHex).\(newHex).swap.tmp"
            let tamperedSwapHigh = ".history.json.FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF.\(expHex).\(newHex).swap.tmp"
            let chosenTampered = (op == "clear") ? tamperedSwapHigh : tamperedSwapLow
            let tamperedURL = devDir.appendingPathComponent(chosenTampered)
            try tamperedBytes.write(to: tamperedURL)
            #expect(chmod(tamperedURL.path, 0o600) == 0)

            // Trigger transient decoder failure on valid swap so item #1 produces `.writeFailed` while sibling
            // tampered swap produces an integrity failure!
            BloodMetricsBridge.decodeHistoryJSONHook = { _ in transientDecodeErr }
            if op == "save" {
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: id)
                    Issue.record("Expected integrity failure to beat retryable warning")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
            } else if op == "clear" {
                do {
                    _ = try store.clearHistory(deviceID: id)
                    Issue.record("Expected mixed clear to abort before canonical deletion (A-S3-51)")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
            } else {
                let sweep = await store.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(!sweep.errors.isEmpty)
            }
            BloodMetricsBridge.decodeHistoryJSONHook = nil

            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(conflicts.contains { (try? Data(contentsOf: devDir.appendingPathComponent($0))) == tamperedBytes })
        }
    }

    @Test("R15-4: Nested rollback and pre-fsync cleanup seal failures and uncertain post-rollback reads fail closed (A-S3-42, N-S3-R14-03)")
    func nestedCleanupSealErrorsAndUncertainPostRollbackReads() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let preExt = try BloodMetricsBridge.encodeHistoryJSON(
            HistoryStoreFile(buckets: [HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 13, utcOffsetSeconds: 0), seconds: 1111)]),
            label: "history.json"
        )
        let extBytes = Data("{\"external\":true}".utf8)

        final class FDBox: @unchecked Sendable {
            private let lock = NSLock()
            private var fd: Int32 = -1
            func set(_ v: Int32) { lock.withLock { fd = v } }
            func get() -> Int32 { lock.withLock { fd } }
            func closeIfOpen() {
                let cur = lock.withLock { () -> Int32 in let x = fd; fd = -1; return x }
                if cur >= 0 { close(cur) }
            }
        }
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Data?
            func set(_ d: Data) { lock.withLock { value = d } }
            func get() -> Data? { lock.withLock { value } }
        }

        // 1) Extended C3(4): same-length rollback staging mutation + `failNextConflictRename = true` MUST
        //    surface `"conflict seal failed"` in BOTH thrown error and `protectionError`, and preserve bytes!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-nested-rollback-seal"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            let rbFD = FDBox()
            defer { rbFD.closeIfOpen() }
            let mutatedBox = DataBox()
            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    try? preExt.write(to: u, options: .atomic)
                }
            }
            store.beforePostRollbackReadHook = { tempURL in
                let fd = open(tempURL.path, O_RDWR)
                if fd >= 0 { rbFD.set(fd) }
            }
            store.beforeFinalCleanupUnlinkHook = { targetURL, name in
                guard targetURL == url else { return }
                let fd = rbFD.get()
                guard fd >= 0 else { return }
                let curBytes = (try? Data(contentsOf: devDir.appendingPathComponent(name))) ?? Data()
                guard !curBytes.isEmpty else { return }
                var mutated = curBytes
                mutated[0] = mutated[0] == UInt8(ascii: "{") ? UInt8(ascii: "[") : UInt8(ascii: "{")
                mutatedBox.set(mutated)
                _ = ftruncate(fd, 0)
                _ = lseek(fd, 0, SEEK_SET)
                _ = mutated.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
            }
            store.failNextConflictRename = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected nested rollback conflict-seal failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            store.beforeCommitHook = nil
            store.beforePostRollbackReadHook = nil
            store.beforeFinalCleanupUnlinkHook = nil
            let storedProt = try #require(store.protectionError(for: .history(deviceID: id)))
            #expect(storedProt.contains("conflict seal failed"))
            #expect(try Data(contentsOf: url) == preExt)

            let expectedMutated = try #require(mutatedBox.get())
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == expectedMutated)
        }

        // 2) Extended H2: pre-fsync `safeUnlinkOpenTempFD` in-place modification + `failNextConflictRename = true`
        //    surfaces `"conflict seal failed"` for BOTH JSON and `salt.key` while preserving external bytes!
        do {
            // JSON
            let dirJ = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirJ) }
            let storeJ = MetricsStore(baseDirectory: dirJ)
            let idJ = "dev-r15-prefsync-seal-json"
            let urlJ = storeJ.historyURL(for: idJ)
            let devDirJ = urlJ.deletingLastPathComponent()
            storeJ.failNextFsync = true
            storeJ.failNextConflictRename = true
            storeJ.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == urlJ else { return }
                let fd = open(devDirJ.appendingPathComponent(name).path, O_RDWR)
                if fd >= 0 {
                    _ = ftruncate(fd, 0)
                    _ = lseek(fd, 0, SEEK_SET)
                    _ = extBytes.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
                    close(fd)
                }
            }
            do {
                try storeJ.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idJ)
                Issue.record("Expected pre-fsync conflict-seal failure for JSON")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            storeJ.beforeErrorCleanupHook = nil
            let protJ = try #require(storeJ.protectionError(for: .history(deviceID: idJ)))
            #expect(protJ.contains("conflict seal failed"))
            let stagedJ = try #require(try FileManager.default.contentsOfDirectory(atPath: devDirJ.path).first { $0.hasSuffix(".stage.tmp") })
            #expect(try Data(contentsOf: devDirJ.appendingPathComponent(stagedJ)) == extBytes)

            // Salt
            let dirS = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirS) }
            let storeS = MetricsStore(baseDirectory: dirS)
            let saltURL = dirS.appendingPathComponent("salt.key")
            storeS.failNextFsync = true
            storeS.failNextConflictRename = true
            storeS.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURL else { return }
                let fd = open(dirS.appendingPathComponent(name).path, O_RDWR)
                if fd >= 0 {
                    _ = ftruncate(fd, 0)
                    _ = lseek(fd, 0, SEEK_SET)
                    _ = extBytes.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
                    close(fd)
                }
            }
            do {
                _ = try storeS.deviceID(forRawAddress: "AA:BB:CC:DD:EE:42")
                Issue.record("Expected pre-fsync conflict-seal failure for salt.key")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            storeS.beforeErrorCleanupHook = nil
            let stagedS = try #require(try FileManager.default.contentsOfDirectory(atPath: dirS.path).first { $0.hasSuffix(".stage.tmp") })
            #expect(try Data(contentsOf: dirS.appendingPathComponent(stagedS)) == extBytes)
        }

        // 3) Uncertain post-rollback read (`beforePostRollbackReadHook` replacing `tempName` with symlink or
        //    `0000` unreadable file during `performDisplacedFchmod` rollback) MUST fail closed with protection (N-S3-R14-03)!
        for tamperKind in ["symlink", "unreadable"] {
            let dir = try makeTempMetricsDirectory()
            defer {
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("devices/dev-r15-postrb-\(tamperKind)").path) {
                    for e in entries {
                        _ = chmod(dir.appendingPathComponent("devices/dev-r15-postrb-\(tamperKind)/\(e)").path, 0o600)
                    }
                }
                try? FileManager.default.removeItem(at: dir)
            }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r15-postrb-\(tamperKind)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            #expect(chmod(url.path, 0o644) == 0)

            let decoyTarget = dir.appendingPathComponent("decoy.txt")
            try Data("decoy".utf8).write(to: decoyTarget)
            store.failNextDisplacedChmod = true
            store.beforePostRollbackReadHook = { tempURL in
                if tamperKind == "symlink" {
                    try? FileManager.default.removeItem(at: tempURL)
                    try? FileManager.default.createSymbolicLink(at: tempURL, withDestinationURL: decoyTarget)
                } else {
                    _ = chmod(tempURL.path, 0o000)
                }
            }
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected integrity failure on uncertain post-rollback read")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforePostRollbackReadHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            // Subsequent save MUST fail closed against protection!
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            }
        }
    }

    @Test("R15-5: Newly published JSON rejects non-private mode and hard links on create and replace (A-S3-48)")
    func newlyPublishedJSONRequiresPrivateSingleLink() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for opKind in ["create", "replace"] {
            for timing in ["prePublish", "postPublish"] {
                for mutation in ["chmod0644", "hardLink"] {
                    let dir = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let store = MetricsStore(baseDirectory: dir)
                    let id = "dev-r15-priv-\(opKind)-\(timing)-\(mutation)"
                    try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    let url = store.historyURL(for: id)
                    let devDir = url.deletingLastPathComponent()
                    let hardLinkURL = dir.appendingPathComponent("external-hardlink.json")
                    var origA: Data? = nil
                    if opKind == "replace" {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        origA = try Data(contentsOf: url)
                    }

                    if timing == "prePublish" {
                        store.beforeCommitHook = { action in
                            let match: Bool
                            switch action {
                            case .create(let u): match = (opKind == "create" && u == url)
                            case .replace(let u): match = (opKind == "replace" && u == url)
                            case .remove: match = false
                            }
                            guard match else { return }
                            guard let writeTmp = (try? FileManager.default.contentsOfDirectory(atPath: devDir.path))?
                                .first(where: { $0.hasSuffix(".write.tmp") }) else { return }
                            let targetPath = devDir.appendingPathComponent(writeTmp).path
                            if mutation == "chmod0644" {
                                _ = chmod(targetPath, 0o644)
                            } else {
                                _ = link(targetPath, hardLinkURL.path)
                            }
                        }
                    } else {
                        store.beforeTrustAdvanceHook = { action in
                            let match: Bool
                            switch action {
                            case .create(let u): match = (opKind == "create" && u == url)
                            case .replace(let u): match = (opKind == "replace" && u == url)
                            case .remove: match = false
                            }
                            guard match else { return }
                            if mutation == "chmod0644" {
                                _ = chmod(url.path, 0o644)
                            } else {
                                _ = link(url.path, hardLinkURL.path)
                            }
                        }
                    }

                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [opKind == "create" ? b1 : b2]), deviceID: id)
                        Issue.record("Expected integrity failure for \(opKind)/\(timing)/\(mutation)")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    store.beforeCommitHook = nil
                    store.beforeTrustAdvanceHook = nil
                    #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                    // Trust was NOT advanced: subsequent write MUST fail closed!
                    #expect(throws: MetricsStoreError.self) {
                        try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    }

                    if timing == "prePublish" {
                        if opKind == "create" {
                            #expect(!FileManager.default.fileExists(atPath: url.path))
                        } else {
                            #expect(try Data(contentsOf: url) == origA)
                        }
                    } else if opKind == "replace", let origA {
                        // Original A survives byte-for-byte in `.conflict.stage.tmp` across reopen + sweep!
                        let reopened = MetricsStore(baseDirectory: dir)
                        _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                        let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                        #expect(conflicts.count == 1)
                        #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
                    }
                }
            }
        }
    }

    // MARK: - 21. Round 16 Persistence & Recovery Hardening Proofs (A-S3-49..54, N-S3-R15-01..02)

    @Test("R16-1: Failed fsync and initial staging rename preserve last good copy on canonical loss or corruption (A-S3-49)")
    func failedFsyncAndInitialStageRenamePreserveLastGoodCopy() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        for failureKind in ["fsync", "initialRename"] {
            for lossMode in ["remove", "corrupt"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r16-\(failureKind)-\(lossMode)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origB1 = try Data(contentsOf: url)

                if failureKind == "fsync" {
                    store.failNextFsync = true
                } else {
                    store.failNextInitialStageRename = true
                }
                store.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == url else { return }
                    if lossMode == "remove" {
                        try? FileManager.default.removeItem(at: url)
                    } else {
                        try? Data("{corrupt".utf8).write(to: url, options: .atomic)
                    }
                }
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    Issue.record("Expected integrity failure for \(failureKind)/\(lossMode)")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.afterFinalCleanupDigestHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }

            // Intact-canonical control: retryable `.writeFailed`, zero protection, clean staging removal!
            let dirOK = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dirOK) }
            let storeOK = MetricsStore(baseDirectory: dirOK)
            let idOK = "dev-r16-\(failureKind)-intact"
            try storeOK.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: idOK, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try storeOK.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idOK)
            let urlOK = storeOK.historyURL(for: idOK)
            let devDirOK = urlOK.deletingLastPathComponent()
            let origOK = try Data(contentsOf: urlOK)

            if failureKind == "fsync" {
                storeOK.failNextFsync = true
            } else {
                storeOK.failNextInitialStageRename = true
            }
            do {
                try storeOK.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: idOK)
                Issue.record("Expected retryable error for intact control \(failureKind)")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(storeOK.protectionError(for: .history(deviceID: idOK)) == nil)
            #expect(try Data(contentsOf: urlOK) == origOK)
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDirOK.path).contains { $0.hasSuffix(".stage.tmp") || $0.hasSuffix(".write.tmp") }))
        }
    }

    @Test("R16-2: Recovery and final cleanup reject non-private or hard-linked replacement and preserve original A (A-S3-50)")
    func recoveryAndFinalCleanupPreserveOriginalOnNonPrivateReplacement() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for mutation in ["chmod0644", "hardLink"] {
            // 1) Post-publish non-private/hard-linked B + failed conflict seal (`failNextConflictRename = true`):
            //    `.swap.tmp(A, B)` survives on disk, and reopen + sweep MUST reject B and preserve A in `.conflict.stage.tmp`!
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r16-rec-nonpriv-\(mutation)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)
                let linkURL = dir.appendingPathComponent("hardlink-rec.json")

                store.failNextConflictRename = true
                store.beforeTrustAdvanceHook = { action in
                    guard case .replace(let u) = action, u == url else { return }
                    if mutation == "chmod0644" {
                        _ = chmod(url.path, 0o644)
                    } else {
                        _ = link(url.path, linkURL.path)
                    }
                }
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    Issue.record("Expected integrity failure for non-private publish with seal fail")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                    #expect(err.localizedDescription.contains("conflict seal failed"))
                }
                store.beforeTrustAdvanceHook = nil
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") })

                // Reopen + sweep MUST NOT unlink `.swap.tmp(A, B)`; seals exact original A into `.conflict.stage.tmp`!
                let reopened = MetricsStore(baseDirectory: dir)
                let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(!sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
            }

            // 2) Late metadata change (`chmod 0644` / `link`) on canonical B inside `afterFinalCleanupDigestHook`
            //    at final cleanup boundary MUST fail closed, reconcile trust, and preserve original A!
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r16-late-nonpriv-\(mutation)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origA = try Data(contentsOf: url)
                let linkURL = dir.appendingPathComponent("hardlink-late.json")

                store.afterFinalCleanupDigestHook = { targetURL, _ in
                    guard targetURL == url else { return }
                    if mutation == "chmod0644" {
                        _ = chmod(url.path, 0o644)
                    } else {
                        _ = link(url.path, linkURL.path)
                    }
                }
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    Issue.record("Expected integrity failure for late non-private change")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.afterFinalCleanupDigestHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
            }
        }
    }

    @Test("R16-3: Mixed staging failures abort explicit clear cleanly in both orders/kinds and prioritize integrity across swaps and removals (A-S3-51, N-S3-R15-02)")
    func mixedStagingFailuresAbortClearAndPrioritizeIntegrity() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )
        let tamperedBytes = Data("{\"tampered\":true}".utf8)

        // 1) Mixed explicit clear (`A-S3-51`): BOTH directory orders (`low`, `high`) AND BOTH data kinds (`history`, `battery`)!
        for fileKind in ["history", "battery"] {
            for order in ["low", "high"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r16-mixed-clear-\(fileKind)-\(order)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: nil), deviceID: id)

                store.failNextCleanupUnlink = true
                if fileKind == "history" {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                } else {
                    try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: nil), deviceID: id)
                }
                let url = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let canonBefore = try Data(contentsOf: url)
                let fileName = fileKind == "history" ? "history.json" : "battery.json"
                let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)

                let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasPrefix(".\(fileName).") && $0.hasSuffix(".swap.tmp") })
                let parts = validSwap.split(separator: ".")
                let expHex = String(parts[3])
                let newHex = String(parts[4])
                let uuid = (order == "low") ? "00000000-0000-0000-0000-000000000001" : "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"
                let tamperedSwap = ".\(fileName).\(uuid).\(expHex).\(newHex).swap.tmp"
                let tamperedURL = devDir.appendingPathComponent(tamperedSwap)
                try tamperedBytes.write(to: tamperedURL)
                #expect(chmod(tamperedURL.path, 0o600) == 0)

                // Attempt 1 under transient decoder failure: MUST abort BEFORE canonical deletion,
                // keep integrity error + protection, seal ONLY tampered sibling, and leave legitimate `.swap.tmp` unsealed!
                if fileKind == "history" {
                    BloodMetricsBridge.decodeHistoryJSONHook = { _ in transientDecodeErr }
                } else {
                    BloodMetricsBridge.decodeBatteryJSONHook = { _ in transientDecodeErr }
                }
                do {
                    if fileKind == "history" {
                        _ = try store.clearHistory(deviceID: id)
                    } else {
                        _ = try store.clearBattery(deviceID: id)
                    }
                    Issue.record("Expected mixed clear to abort before canonical deletion")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                BloodMetricsBridge.decodeHistoryJSONHook = nil
                BloodMetricsBridge.decodeBatteryJSONHook = nil

                #expect(store.protectionError(for: kind) != nil)
                #expect(try Data(contentsOf: url) == canonBefore)
                let midEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(midEntries.contains(validSwap))
                let midConflicts = midEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(midConflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(midConflicts[0])) == tamperedBytes)

                // Attempt 2 (healthy retry): MUST delete BOTH canonical file AND legitimate `.swap.tmp`,
                // leaving ONLY the genuine tampered `.conflict.stage.tmp`!
                if fileKind == "history" {
                    _ = try store.clearHistory(deviceID: id)
                } else {
                    _ = try store.clearBattery(deviceID: id)
                }
                #expect(!FileManager.default.fileExists(atPath: url.path))
                let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!postEntries.contains { $0.hasPrefix(".\(fileName).") && ($0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp")) })
                let postConflicts = postEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(postConflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(postConflicts[0])) == tamperedBytes)
            }
        }

        // 2) Warning-before-integrity ordering (`high` UUID tampered sibling) across `save`, `sweep`, and `.remove.tmp` creation (`N-S3-R15-02`)!
        for op in ["save", "sweep"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r16-order-high-\(op)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            store.failNextCleanupUnlink = true
            try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            let devDir = store.historyURL(for: id).deletingLastPathComponent()
            let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".swap.tmp") })
            let parts = validSwap.split(separator: ".")
            let tamperedHigh = ".history.json.FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF.\(parts[3]).\(parts[4]).swap.tmp"
            let tURL = devDir.appendingPathComponent(tamperedHigh)
            try tamperedBytes.write(to: tURL)
            #expect(chmod(tURL.path, 0o600) == 0)

            BloodMetricsBridge.decodeHistoryJSONHook = { _ in transientDecodeErr }
            if op == "save" {
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: id)
                    Issue.record("Expected integrity failure to beat earlier warning in save")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
            } else {
                let sweep = await store.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(!sweep.errors.isEmpty)
            }
            BloodMetricsBridge.decodeHistoryJSONHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == tamperedBytes)
        }

        // 3) Multi-item `.remove.tmp` warning-before-integrity during fresh creation (`resolveOwnedRemovalsForAbsentCanonical`)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r16-multi-remove-high"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            store.failNextOwnedRename = true
            let gen = store.currentGeneration(for: .history(deviceID: id))
            try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
            let validRem = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".remove.tmp") })
            let parts = validRem.split(separator: ".")
            // Rename valid `.remove.tmp` to low UUID and plant tampered `.remove.tmp` at high UUID so warning fires FIRST!
            let lowValid = ".history.json.00000000-0000-0000-0000-000000000001.\(parts[3]).remove.tmp"
            try FileManager.default.moveItem(at: devDir.appendingPathComponent(validRem), to: devDir.appendingPathComponent(lowValid))
            let highTampered = ".history.json.FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF.\(parts[3]).remove.tmp"
            let tURL = devDir.appendingPathComponent(highTampered)
            try tamperedBytes.write(to: tURL)
            #expect(chmod(tURL.path, 0o600) == 0)

            store.failNextCleanupUnlink = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected tampered .remove.tmp integrity failure to beat earlier unlink warning")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == tamperedBytes)
        }
    }

    @Test("R16-4: Failed retryable clear preserves pending observation through shutdown while successful clear and retry cancel it (A-S3-52)")
    func failedRetryableClearPreservesPendingSaveThroughShutdown() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )

        func makeBatteryFixture() throws -> (URL, MetricsStore, String, String) {
            let dir = try makeTempMetricsDirectory()
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:52"
            let id = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: BatteryReadingRecord(percent: 82, charging: false, recordedAt: now.addingTimeInterval(-600))), deviceID: id)
            store.failNextCleanupUnlink = true
            try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: BatteryReadingRecord(percent: 78, charging: false, recordedAt: now.addingTimeInterval(-120))), deviceID: id)
            return (dir, store, addr, id)
        }

        // 1) Failed retryable clear + immediate shutdown MUST persist pending fresh 64% reading!
        do {
            let (dir, store, addr, id) = try makeBatteryFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let metrics = ListeningMetrics(
                store: store,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 10_000, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                saveDebounceDelay: .seconds(60),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 64, charging: false))
            #expect(store.pendingSaveCount == 1)

            BloodMetricsBridge.decodeBatteryJSONHook = { _ in
                BloodMetricsBridge.decodeBatteryJSONHook = nil
                return transientDecodeErr
            }
            metrics.clearBattery(for: id)
            BloodMetricsBridge.decodeBatteryJSONHook = nil
            #expect(store.protectionError(for: .battery(deviceID: id)) == nil)
            #expect(store.pendingSaveCount == 1)

            metrics.stop()
            let reloaded = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
            #expect(reloaded.lastReading?.percent == 64)
        }

        // 2) Control: failed retryable clear followed by healthy retry clear + shutdown permanently cancels pending save!
        do {
            let (dir, store, addr, id) = try makeBatteryFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let metrics = ListeningMetrics(
                store: store,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 10_100, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                saveDebounceDelay: .seconds(60),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 64, charging: false))

            BloodMetricsBridge.decodeBatteryJSONHook = { _ in
                BloodMetricsBridge.decodeBatteryJSONHook = nil
                return transientDecodeErr
            }
            metrics.clearBattery(for: id)
            BloodMetricsBridge.decodeBatteryJSONHook = nil
            #expect(store.pendingSaveCount == 1)

            metrics.clearBattery(for: id)
            #expect(store.pendingSaveCount == 0)
            metrics.stop()
            let reloaded = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
            #expect(reloaded.segments.isEmpty)
            #expect(reloaded.lastReading == nil)
        }

        // 3) Control: immediate successful clear + shutdown permanently cancels pending save!
        do {
            let (dir, store, addr, id) = try makeBatteryFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let metrics = ListeningMetrics(
                store: store,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 10_200, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                saveDebounceDelay: .seconds(60),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 64, charging: false))
            metrics.clearBattery(for: id)
            #expect(store.pendingSaveCount == 0)
            metrics.stop()
            let reloaded = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id)
            #expect(reloaded.segments.isEmpty)
            #expect(reloaded.lastReading == nil)
        }
    }

    @Test("R16-5: Nested cleanup warnings propagate without poisoning protection across fsync and rollback failures (A-S3-53)")
    func nestedCleanupWarningsPropagateRetryably() throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        // 1) JSON fsync + cleanup unlink failure
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r16-warn-json"
            store.failNextFsync = true
            store.failNextCleanupUnlink = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable fsync + cleanup warning error")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("staging cleanup warning"))
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
        }

        // 2) Salt fsync + cleanup unlink failure
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            store.failNextFsync = true
            store.failNextCleanupUnlink = true
            do {
                _ = try store.deviceID(forRawAddress: "AA:BB:CC:DD:EE:53")
                Issue.record("Expected retryable salt fsync + cleanup warning error")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("staging cleanup warning"))
            }
        }

        // 3) Rollback cleanup unlink failure (`failNextDisplacedChmod` + `failNextCleanupUnlink`)
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r16-warn-rollback"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.failNextDisplacedChmod = true
            store.failNextCleanupUnlink = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected retryable rollback + cleanup warning error")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("rollback cleanup warning"))
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origB1)
        }
    }

    @Test("R16-6: Fresh salt creation enforces private single-link and exact content invariants before caching (A-S3-54, N-S3-R15-01)")
    func freshSaltEnforcesPrivateSingleLinkAndContentInvariants() throws {
        let addr = "AA:BB:CC:DD:EE:54"

        // 1) Pre-publish mutations on `.salt.key.*.write.tmp` (`chmod0644`, `hardLink`, `overwrite`):
        //    MUST reject BEFORE `RENAME_EXCL` (canonical `salt.key` never created), never cache, and allow clean recovery!
        for mutation in ["chmod0644", "hardLink", "overwrite"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let linkURL = dir.appendingPathComponent("salt-hardlink.key")
            let injectedSalt = Data((0..<32).map { UInt8(($0 * 11 + 5) & 0xFF) })

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                guard let writeTmp = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
                    .first(where: { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".write.tmp") }) else { return }
                let targetPath = dir.appendingPathComponent(writeTmp).path
                switch mutation {
                case "chmod0644":
                    _ = chmod(targetPath, 0o644)
                case "hardLink":
                    _ = link(targetPath, linkURL.path)
                default:
                    let fd = open(targetPath, O_RDWR)
                    if fd >= 0 {
                        _ = ftruncate(fd, 0)
                        _ = lseek(fd, 0, SEEK_SET)
                        _ = injectedSalt.withUnsafeBytes { raw in write(fd, raw.baseAddress!, raw.count) }
                        close(fd)
                    }
                }
            }
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected salt pre-publish rejection for \(mutation)")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeCommitHook = nil
            #expect(!FileManager.default.fileExists(atPath: saltURL.path))

            // Retry publishes a clean private single-link salt and matches a fresh store!
            let recoveredID = try store.deviceID(forRawAddress: addr)
            let freshID = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recoveredID == freshID)
            #expect(recoveredID != DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: injectedSalt))
        }

        // 2) Post-publish mutations on newly created `salt.key` (`chmod0644`, `hardLink`) inside `beforeSaltPublishVerifyHook`:
        //    MUST reject before caching identity, and clean replacement recovers deterministically!
        for mutation in ["chmod0644", "hardLink"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let linkURL = dir.appendingPathComponent("salt-post-hardlink.key")

            store.beforeSaltPublishVerifyHook = { u in
                guard u == saltURL else { return }
                if mutation == "chmod0644" {
                    _ = chmod(u.path, 0o644)
                } else {
                    _ = link(u.path, linkURL.path)
                }
            }
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected salt post-publish rejection for \(mutation)")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeSaltPublishVerifyHook = nil

            // Replace with clean single-link private salt and verify fresh derivation matches (nothing stale cached)!
            try FileManager.default.removeItem(at: saltURL)
            if FileManager.default.fileExists(atPath: linkURL.path) {
                try FileManager.default.removeItem(at: linkURL)
            }
            let recoveredID = try store.deviceID(forRawAddress: addr)
            let freshID = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recoveredID == freshID)
        }
    }

    // MARK: - 22. Round 17 Persistence, Recovery, Salt, and Ordering Proofs (A-S3-55..57, A-S3-53, A-S3-54, N-S3-R16-01, N-S3-R15-02)

    @Test("R17-1: Interrupted .beforeCommit replacement and ambiguous legacy .write.tmp preserve last good copy on canonical loss or corruption (A-S3-55)")
    func interruptedBeforeCommitReplacementAndLegacyWritePreserveLastGoodCopy() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        // 1) Identical-byte replacement interrupted at `.beforeCommit` -> canonical removed or corrupted ->
        //    reopen + sweep MUST NOT unlink `.write.tmp`; seals exact `b1` bytes as `.conflict.stage.tmp`!
        for lossMode in ["remove", "corrupt"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r17-beforecommit-\(lossMode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)

            store.interruptAtStage = .beforeCommit
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            }
            store.interruptAtStage = nil
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasPrefix(".history.json.") && $0.hasSuffix(".write.tmp") })

            if lossMode == "remove" {
                try FileManager.default.removeItem(at: url)
            } else {
                try Data("{corrupt".utf8).write(to: url, options: .atomic)
            }

            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
        }

        // 2) Intact-canonical control (including legacy `0644`): `.beforeCommit` replacement cleanly removed on reopen + sweep!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r17-beforecommit-intact"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.interruptAtStage = .beforeCommit
            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            }
            store.interruptAtStage = nil

            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origB1)
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
        }

        // 3) Ambiguous legacy 2-part JSON `.write.tmp`: preserved when canonical is missing, corrupt, or different;
        //    cleaned up ONLY when canonical survives with exact matching bytes!
        for mode in ["remove", "corrupt", "different", "matching"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r17-legacy-write-\(mode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            let b1Hex = SHA256.hash(data: origB1).map { String(format: "%02x", $0) }.joined()
            switch mode {
            case "remove":
                try FileManager.default.removeItem(at: url)
            case "corrupt":
                try Data("{corrupt".utf8).write(to: url, options: .atomic)
            case "different":
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            default:
                break
            }
            let legacyName = ".history.json.\(UUID().uuidString).\(b1Hex).write.tmp"
            let legacyURL = devDir.appendingPathComponent(legacyName)
            try origB1.write(to: legacyURL)
            #expect(chmod(legacyURL.path, 0o600) == 0)

            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            if mode == "matching" {
                #expect(sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
            } else {
                #expect(!sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }
        }
    }

    @Test("R17-2: Unsuccessful rollback refuses committed-success receipt when surviving replacement is non-private or hard-linked (A-S3-56)")
    func unsuccessfulRollbackRefusesCommittedSuccessForUnsafeReplacement() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let accurateRuns = (0..<5).map { i in
            DischargeSegment(
                recordedAt: now.addingTimeInterval(-Double(5 - i) * 7200),
                durationSeconds: 3600, dropPercent: 10,
                calibrationCheck: BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 12, actualHoursToEndpoint: 11.0)
            )
        }

        for mutation in ["chmod0644", "hardLink"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let seed = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:56"
            let id = try seed.deviceID(forRawAddress: addr)
            try seed.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: nil, createdAt: now, lastSeenAt: now)
            ]))
            try seed.saveBattery(BatteryStoreFile(segments: accurateRuns, lastReading: nil), deviceID: id)

            let live = MetricsStore(baseDirectory: dir)
            let metrics = ListeningMetrics(
                store: live,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 7700, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 65, charging: false))
            let idxURL = dir.appendingPathComponent("index.json")
            let linkURL = dir.appendingPathComponent("index-hardlink.json")
            live.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == idxURL else { return }
                let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                for item in items where item.hasPrefix(".index.json.") && item.hasSuffix(".swap.tmp") {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(item))
                }
                if mutation == "chmod0644" {
                    _ = chmod(idxURL.path, 0o644)
                } else {
                    _ = link(idxURL.path, linkURL.path)
                }
            }
            // Unsafe replacement MUST NOT receive committed-success treatment!
            #expect(metrics.claimCalibrationNotice(for: id) == false)
            live.beforeTrustAdvanceHook = nil
            #expect(metrics.storageError != nil)
            #expect(live.protectionError(for: .index) != nil)
            metrics.stop()
        }
    }

    @Test("R17-3: Identical-byte rollback with failed cleanup stays writable on immediate retry and reopened recovery (A-S3-57)")
    func identicalByteRollbackWithFailedCleanupStaysWritable() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for recoveryMode in ["immediateRetry", "reopenSweep"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r17-rollback-\(recoveryMode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            // Combine M5c (identical bytes on 0644) with R16-5 (failNextDisplacedChmod + failNextCleanupUnlink)
            store.failNextDisplacedChmod = true
            store.failNextCleanupUnlink = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable rollback + cleanup warning error")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("rollback cleanup warning"))
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origB1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

            if recoveryMode == "immediateRetry" {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                #expect((st.st_mode & 0o777) == 0o600)
                let post = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!post.contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
            } else {
                let reopened = MetricsStore(baseDirectory: dir)
                let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                let postSweep = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!postSweep.contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
                // Remains cleanly writable after recovery!
                try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
            }
        }
    }

    @Test("R17-4: Rejected fresh and concurrent unsafe salts stay rejected across retries and preserve nested cleanup warnings (A-S3-54, A-S3-53)")
    func rejectedUnsafeSaltsStayRejectedAndPreserveCleanupWarnings() throws {
        let addr = "AA:BB:CC:DD:EE:57"

        // 1) Post-publish hard-linked fresh salt stays rejected on SAME store without removing either link,
        //    and recovers ONLY after safe replacement!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let linkURL = dir.appendingPathComponent("salt-hardlink-stay.key")

            store.beforeSaltPublishVerifyHook = { u in
                guard u == saltURL else { return }
                _ = link(u.path, linkURL.path)
            }
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected initial post-publish hard-linked salt rejection")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeSaltPublishVerifyHook = nil

            // Retry WITHOUT removing either link -> MUST keep rejecting!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection for unreplaced hard-linked fresh salt")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Even removing only the extra link while keeping the same compromised inode MUST keep rejecting!
            try FileManager.default.removeItem(at: linkURL)
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection for same compromised fresh salt inode")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Safe replacement (removing compromised inode so a clean private single-link salt is created) recovers cleanly!
            try FileManager.default.removeItem(at: saltURL)
            let recovered = try store.deviceID(forRawAddress: addr)
            let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recovered == fresh)
        }

        // 2) Concurrent `EEXIST` unsafe salt (`chmod0644` and `hardLink`) combined with `failNextCleanupUnlink = true`:
        //    MUST surface BOTH the unsafe salt integrity error AND the staging cleanup warning, cache nothing,
        //    keep rejecting on retry, and recover only after safe replacement!
        for mutation in ["chmod0644", "hardLink"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let linkURL = dir.appendingPathComponent("salt-eexist-link.key")
            let concurrentSalt = Data((0..<32).map { UInt8(($0 * 17 + 9) & 0xFF) })

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                try? concurrentSalt.write(to: saltURL, options: .atomic)
                if mutation == "chmod0644" {
                    _ = chmod(saltURL.path, 0o644)
                } else {
                    _ = chmod(saltURL.path, 0o600)
                    _ = link(saltURL.path, linkURL.path)
                }
            }
            store.failNextCleanupUnlink = true

            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected concurrent unsafe salt + cleanup warning error for \(mutation)")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("staging cleanup warning"))
                if mutation == "chmod0644" {
                    #expect(err.localizedDescription.contains("not private"))
                } else {
                    #expect(err.localizedDescription.contains("multiple hard links"))
                }
            }
            store.beforeCommitHook = nil

            // Retry on SAME store without fixing disk -> STILL rejected (nothing cached)!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection on retry for concurrent unsafe salt \(mutation)")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Replace with clean single-link private salt -> recovers cleanly!
            try FileManager.default.removeItem(at: saltURL)
            if FileManager.default.fileExists(atPath: linkURL.path) {
                try FileManager.default.removeItem(at: linkURL)
            }
            let recovered = try store.deviceID(forRawAddress: addr)
            let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recovered == fresh)
            #expect(recovered != DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: concurrentSalt))
        }
    }

    @Test("R17-5: Deterministic enumeration order proofs across save, sweep, explicit clear (decoder + RENAME_EXCL EEXIST), and removal recovery (N-S3-R16-01, N-S3-R15-02)")
    func deterministicEnumerationOrderProofsAcrossAllStagingLoops() async throws {
        defer { resetBridgeHooks() }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let b3 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 11, utcOffsetSeconds: 0), seconds: 1200)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)
        let transientDecodeErr = muffle_core_metrics_JsonCodecResult(
            status: 2, found_version: 0, count: 0, required_bytes: 0,
            next_alias_number: 0, last_percent: 0, has_last_reading: 0, last_charging: 0,
            pad0: 0, pad1: 0, pad2: 0, pad3: 0, pad4: 0, pad5: 0, last_recorded_ref: 0
        )
        let tamperedBytes = Data("{\"tampered\":true}".utf8)

        final class OrderTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var observed: [[String]] = []
            func record(_ pair: [String]) { lock.withLock { observed.append(pair) } }
            func all() -> [[String]] { lock.withLock { observed } }
        }

        func installOrderHook(
            on store: MetricsStore,
            firstName: String,
            secondName: String,
            tracker: OrderTracker
        ) {
            store.directoryEntryOrderHook = { _, entries in
                guard entries.contains(firstName), entries.contains(secondName) else { return entries }
                let rest = entries.filter { $0 != firstName && $0 != secondName }
                tracker.record([firstName, secondName])
                return [firstName, secondName] + rest
            }
        }

        // 1) Explicit clear `RENAME_EXCL` `EEXIST` alongside tampered sibling (`N-S3-R16-01`) in BOTH deterministic
        //    orders (`tamperedFirst` and `validFirst`) across BOTH `history` and `battery`!
        for fileKind in ["history", "battery"] {
            for order in ["tamperedFirst", "validFirst"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let addr = "AA:BB:CC:DD:EE:61"
                let id = try store.deviceID(forRawAddress: addr)
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: BatteryReadingRecord(percent: 80, charging: false, recordedAt: now.addingTimeInterval(-600))), deviceID: id)

                store.failNextCleanupUnlink = true
                if fileKind == "history" {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                } else {
                    try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: BatteryReadingRecord(percent: 76, charging: false, recordedAt: now.addingTimeInterval(-120))), deviceID: id)
                }
                let url = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let canonBefore = try Data(contentsOf: url)
                let fileName = fileKind == "history" ? "history.json" : "battery.json"
                let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)

                let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasPrefix(".\(fileName).") && $0.hasSuffix(".swap.tmp") })
                let parts = validSwap.split(separator: ".")
                let validTxID = String(parts[2])
                let expHex = String(parts[3])
                let newHex = String(parts[4])

                // Pre-create exact `ownedName` (including `.s<ino>`) so `renameatx_np(..., RENAME_EXCL)` deterministically fails with `EEXIST`!
                var validSwapSt = stat()
                #expect(lstat(devDir.appendingPathComponent(validSwap).path, &validSwapSt) == 0)
                let blockingOwned = ".\(fileName).\(validTxID).\(expHex).s\(validSwapSt.st_ino).owned.tmp"
                try Data("blocker".utf8).write(to: devDir.appendingPathComponent(blockingOwned))

                let tamperedSwap = ".\(fileName).\(UUID().uuidString).\(expHex).\(newHex).swap.tmp"
                let tamperedURL = devDir.appendingPathComponent(tamperedSwap)
                try tamperedBytes.write(to: tamperedURL)
                #expect(chmod(tamperedURL.path, 0o600) == 0)

                // Queue a pending save on `store` to verify `priorPending` is NOT restored on integrity failure!
                store.scheduleSave(kind: kind, delay: .seconds(60), asyncWrite: { _ in }, syncFlush: { _ in })
                #expect(store.pendingSaveCount == 1)

                let tracker = OrderTracker()
                if order == "tamperedFirst" {
                    installOrderHook(on: store, firstName: tamperedSwap, secondName: validSwap, tracker: tracker)
                } else {
                    installOrderHook(on: store, firstName: validSwap, secondName: tamperedSwap, tracker: tracker)
                }

                do {
                    if fileKind == "history" {
                        _ = try store.clearHistory(deviceID: id)
                    } else {
                        _ = try store.clearBattery(deviceID: id)
                    }
                    Issue.record("Expected integrity failure for mixed RENAME_EXCL EEXIST clear (\(fileKind)/\(order))")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.directoryEntryOrderHook = nil

                let expectedPair = order == "tamperedFirst" ? [tamperedSwap, validSwap] : [validSwap, tamperedSwap]
                #expect(tracker.all().contains(expectedPair))
                #expect(store.protectionError(for: kind) != nil)
                #expect(store.pendingSaveCount == 0)
                #expect(try Data(contentsOf: url) == canonBefore)
                let midEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(midEntries.contains(validSwap))
                let midConflicts = midEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(midConflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(midConflicts[0])) == tamperedBytes)
            }
        }

        // 2) Control: `RENAME_EXCL` `EEXIST` ALONE (no tampered sibling) stays retryable, aborts deletion, and preserves pending save!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:62"
            let id = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: false, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: BatteryReadingRecord(percent: 82, charging: false, recordedAt: now.addingTimeInterval(-600))), deviceID: id)
            store.failNextCleanupUnlink = true
            try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: BatteryReadingRecord(percent: 78, charging: false, recordedAt: now.addingTimeInterval(-120))), deviceID: id)
            let url = store.batteryURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".swap.tmp") })
            let parts = validSwap.split(separator: ".")
            var validSwapSt = stat()
            #expect(lstat(devDir.appendingPathComponent(validSwap).path, &validSwapSt) == 0)
            let blockingOwned = ".battery.json.\(parts[2]).\(parts[3]).s\(validSwapSt.st_ino).owned.tmp"
            try Data("blocker".utf8).write(to: devDir.appendingPathComponent(blockingOwned))

            let metrics = ListeningMetrics(
                store: store,
                clock: FakeMetricsClock(now: now, monotonicSeconds: 10_300, timeZone: utc),
                audioBackend: FakeCoreAudioBackend(),
                saveDebounceDelay: .seconds(60),
                retentionSweepInterval: .zero
            )
            metrics.connect(address: addr)
            metrics.sampleBattery(Battery(percent: 61, charging: false))
            #expect(store.pendingSaveCount == 1)

            metrics.clearBattery(for: id)
            #expect(store.protectionError(for: .battery(deviceID: id)) == nil)
            #expect(store.pendingSaveCount == 1)
            #expect(FileManager.default.fileExists(atPath: url.path))
            try FileManager.default.removeItem(at: devDir.appendingPathComponent(blockingOwned))
            metrics.stop()
            #expect(try MetricsStore(baseDirectory: dir).loadBattery(deviceID: id).lastReading?.percent == 61)
        }

        // 3) Save and Sweep in BOTH deterministic orders (`tamperedFirst` and `validFirst`), asserting sweep's
        //    published error explicitly identifies the integrity failure (`N-S3-R15-02`)!
        for op in ["save", "sweep"] {
            for order in ["tamperedFirst", "validFirst"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r17-det-\(op)-\(order)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                store.failNextCleanupUnlink = true
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                let devDir = store.historyURL(for: id).deletingLastPathComponent()
                let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".swap.tmp") })
                let parts = validSwap.split(separator: ".")
                let tamperedSwap = ".history.json.\(UUID().uuidString).\(parts[3]).\(parts[4]).swap.tmp"
                let tURL = devDir.appendingPathComponent(tamperedSwap)
                try tamperedBytes.write(to: tURL)
                #expect(chmod(tURL.path, 0o600) == 0)

                let tracker = OrderTracker()
                if order == "tamperedFirst" {
                    installOrderHook(on: store, firstName: tamperedSwap, secondName: validSwap, tracker: tracker)
                } else {
                    installOrderHook(on: store, firstName: validSwap, secondName: tamperedSwap, tracker: tracker)
                }

                BloodMetricsBridge.decodeHistoryJSONHook = { _ in transientDecodeErr }
                if op == "save" {
                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [b3]), deviceID: id)
                        Issue.record("Expected integrity failure in save (\(order))")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                } else {
                    let sweep = await store.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    #expect(!sweep.errors.isEmpty)
                    // Require exact equality with the recorded integrity protection error (N-S3-R15-02).
                    let protErr = try #require(store.protectionError(for: .history(deviceID: id)))
                    #expect(sweep.errors.contains(protErr))
                }
                BloodMetricsBridge.decodeHistoryJSONHook = nil
                store.directoryEntryOrderHook = nil

                let expectedPair = order == "tamperedFirst" ? [tamperedSwap, validSwap] : [validSwap, tamperedSwap]
                #expect(tracker.all().contains(expectedPair))
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == tamperedBytes)
            }
        }

        // 3b) Decoder-based explicit clear in BOTH deterministic orders across BOTH `history` and `battery` (`N-S3-R15-02`)!
        for fileKind in ["history", "battery"] {
            for order in ["tamperedFirst", "validFirst"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r18-det-clear-dec-\(fileKind)-\(order)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: nil), deviceID: id)
                store.failNextCleanupUnlink = true
                if fileKind == "history" {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                } else {
                    try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: nil), deviceID: id)
                }
                let url = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let canonBefore = try Data(contentsOf: url)
                let fileName = fileKind == "history" ? "history.json" : "battery.json"
                let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)
                let validSwap = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasPrefix(".\(fileName).") && $0.hasSuffix(".swap.tmp") })
                let parts = validSwap.split(separator: ".")
                let tamperedSwap = ".\(fileName).\(UUID().uuidString).\(parts[3]).\(parts[4]).swap.tmp"
                let tURL = devDir.appendingPathComponent(tamperedSwap)
                try tamperedBytes.write(to: tURL)
                #expect(chmod(tURL.path, 0o600) == 0)

                let tracker = OrderTracker()
                if order == "tamperedFirst" {
                    installOrderHook(on: store, firstName: tamperedSwap, secondName: validSwap, tracker: tracker)
                } else {
                    installOrderHook(on: store, firstName: validSwap, secondName: tamperedSwap, tracker: tracker)
                }
                if fileKind == "history" {
                    BloodMetricsBridge.decodeHistoryJSONHook = { _ in transientDecodeErr }
                } else {
                    BloodMetricsBridge.decodeBatteryJSONHook = { _ in transientDecodeErr }
                }
                do {
                    if fileKind == "history" {
                        _ = try store.clearHistory(deviceID: id)
                    } else {
                        _ = try store.clearBattery(deviceID: id)
                    }
                    Issue.record("Expected integrity failure in deterministic decoder clear (\(fileKind)/\(order))")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                BloodMetricsBridge.decodeHistoryJSONHook = nil
                BloodMetricsBridge.decodeBatteryJSONHook = nil
                store.directoryEntryOrderHook = nil

                let expectedPair = order == "tamperedFirst" ? [tamperedSwap, validSwap] : [validSwap, tamperedSwap]
                #expect(tracker.all().contains(expectedPair))
                #expect(store.protectionError(for: kind) != nil)
                #expect(try Data(contentsOf: url) == canonBefore)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == tamperedBytes)
            }
        }

        // 4) Removal recovery (`resolveOwnedRemovalsForAbsentCanonical`) in BOTH deterministic orders (`tamperedFirst` and `validFirst`)!
        for order in ["tamperedFirst", "validFirst"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r17-det-remove-\(order)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            store.failNextOwnedRename = true
            let gen = store.currentGeneration(for: .history(deviceID: id))
            try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
            let validRem = try #require(try FileManager.default.contentsOfDirectory(atPath: devDir.path).first { $0.hasSuffix(".remove.tmp") })
            let parts = validRem.split(separator: ".")
            let tamperedRem = ".history.json.\(UUID().uuidString).\(parts[3]).remove.tmp"
            let tURL = devDir.appendingPathComponent(tamperedRem)
            try tamperedBytes.write(to: tURL)
            #expect(chmod(tURL.path, 0o600) == 0)

            let tracker = OrderTracker()
            if order == "tamperedFirst" {
                installOrderHook(on: store, firstName: tamperedRem, secondName: validRem, tracker: tracker)
            } else {
                installOrderHook(on: store, firstName: validRem, secondName: tamperedRem, tracker: tracker)
            }
            store.failNextCleanupUnlink = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure in removal recovery (\(order))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.directoryEntryOrderHook = nil

            let expectedPair = order == "tamperedFirst" ? [tamperedRem, validRem] : [validRem, tamperedRem]
            #expect(tracker.all().contains(expectedPair))
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == tamperedBytes)
        }
    }

    // MARK: - 23. Round 18 Salt Pre-Publish Hard-Link, .beforeSwap Identical-Byte, and Directory Fsync Proofs (A-S3-54, A-S3-58, A-S3-59)

    @Test("R18-1: Prepared salt hard-linked directly to salt.key stays rejected across retries until safe replacement (A-S3-54)")
    func preparedSaltHardLinkedDirectlyToCanonicalStaysRejected() throws {
        let addr = "AA:BB:CC:DD:EE:64"
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let saltURL = dir.appendingPathComponent("salt.key")

        final class PathBox: @unchecked Sendable {
            private let lock = NSLock()
            private var path: String?
            func set(_ p: String) { lock.withLock { path = p } }
            func get() -> String? { lock.withLock { path } }
        }
        let stagedBox = PathBox()

        store.beforeCommitHook = { action in
            guard case .create(let u) = action, u == saltURL else { return }
            guard let writeTmp = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
                .first(where: { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".write.tmp") }) else { return }
            let targetPath = dir.appendingPathComponent(writeTmp).path
            stagedBox.set(targetPath)
            _ = link(targetPath, saltURL.path)
        }

        // 1) Initial lookup fails pre-publish verification (`st_nlink == 2`) and records compromised inode!
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected pre-publish rejection when prepared salt is hard-linked to salt.key")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }
        store.beforeCommitHook = nil
        #expect(FileManager.default.fileExists(atPath: saltURL.path))

        // 2) Repeated lookup on SAME store without removing either link MUST reject again!
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected repeated rejection while both hard links remain")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 3) Removing only the extra staging link (leaving `st_nlink == 1` on the same compromised inode)
        //    MUST STILL reject on the SAME store!
        let stagedPath = try #require(stagedBox.get())
        try FileManager.default.removeItem(atPath: stagedPath)
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected repeated rejection after removing only the extra staging link")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 4) Safe replacement (removing compromised `salt.key` so a clean fresh private single-link salt is created) recovers!
        try FileManager.default.removeItem(at: saltURL)
        let recovered = try store.deviceID(forRawAddress: addr)
        let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
        #expect(recovered == fresh)
    }

    @Test("R18-2: Identical-byte legacy 0644 replacement interrupted at .beforeSwap stays writable while unsafe published B is still rejected (A-S3-58)")
    func identicalByteLegacyBeforeSwapInterruptionRecoversCleanly() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for mode in ["immediateRetry", "reopenSweep", "explicitClear"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r18-beforeswap-\(mode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.interruptAtStage = .beforeSwap
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected simulated interruption at .beforeSwap")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            store.interruptAtStage = nil
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") })

            switch mode {
            case "immediateRetry":
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                #expect((st.st_mode & 0o777) == 0o600)
                let post = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!post.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
            case "reopenSweep":
                let reopened = MetricsStore(baseDirectory: dir)
                let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(try Data(contentsOf: url) == origB1)
                let post = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!post.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
                try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
            default:
                let reopened = MetricsStore(baseDirectory: dir)
                let warn = try reopened.clearHistory(deviceID: id)
                #expect(warn == nil)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(!FileManager.default.fileExists(atPath: url.path))
                let post = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(!post.contains { $0.hasSuffix(".swap.tmp") || $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".conflict.stage.tmp") })
            }
        }

        // Control: genuinely published identical-byte B mutated to `0644` or hard-linked AFTER `RENAME_SWAP`
        // (with failed conflict seal leaving `.swap.tmp(H, H, i<origIno>)` where `stageIno == origIno`) MUST STILL
        // be rejected on reopen + sweep and preserve original A!
        for mutation in ["chmod0644", "hardLink"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r18-postswap-unsafe-\(mutation)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origA = try Data(contentsOf: url)
            let linkURL = dir.appendingPathComponent("postswap-identical-link.json")

            store.failNextConflictRename = true
            store.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == url else { return }
                if mutation == "chmod0644" {
                    _ = chmod(url.path, 0o644)
                } else {
                    _ = link(url.path, linkURL.path)
                }
            }
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected integrity failure for unsafe identical-byte published B (\(mutation))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".swap.tmp") })

            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(!sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origA)
        }
    }

    @Test("R18-3: Directory fsync failures abort explicit clear before deletion and skip destructive rollback unlink retryably (A-S3-59)")
    func directoryFsyncFailuresEnforceDurabilityBarriers() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let utc = TimeZone(secondsFromGMT: 0)!
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)

        // 1) Explicit clear promotion + retry directory-sync barrier (`history` and `battery`):
        //    failed directory fsync aborts BEFORE deleting canonical file, keeps `protectionError == nil`,
        //    preserves pending observation through shutdown, and clears cleanly once sync succeeds!
        for fileKind in ["history", "battery"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:65"
            let id = try store.deviceID(forRawAddress: addr)
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: BatteryReadingRecord(percent: 84, charging: false, recordedAt: now.addingTimeInterval(-600))), deviceID: id)
            store.failNextCleanupUnlink = true
            if fileKind == "history" {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            } else {
                try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: BatteryReadingRecord(percent: 79, charging: false, recordedAt: now.addingTimeInterval(-120))), deviceID: id)
            }
            let url = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let canonBefore = try Data(contentsOf: url)
            let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)

            store.scheduleSave(kind: kind, delay: .seconds(60), asyncWrite: { _ in }, syncFlush: { _ in })
            #expect(store.pendingSaveCount == 1)

            // Attempt 1: promotion `performDirFsync` fails -> aborts BEFORE `removeFileExplicitly`, preserves pending!
            store.failNextDirFsync = true
            do {
                if fileKind == "history" {
                    _ = try store.clearHistory(deviceID: id)
                } else {
                    _ = try store.clearBattery(deviceID: id)
                }
                Issue.record("Expected retryable directory fsync failure on explicit clear attempt 1 (\(fileKind))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("directory synchronization failed"))
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(store.pendingSaveCount == 1)
            #expect(try Data(contentsOf: url) == canonBefore)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".owned.tmp") })

            // Attempt 2: pre-deletion barrier for existing `.owned.tmp` ALSO fails `performDirFsync` -> STILL aborts!
            store.failNextDirFsync = true
            do {
                if fileKind == "history" {
                    _ = try store.clearHistory(deviceID: id)
                } else {
                    _ = try store.clearBattery(deviceID: id)
                }
                Issue.record("Expected retryable directory fsync failure on explicit clear attempt 2 (\(fileKind))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("directory synchronization failed"))
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(store.pendingSaveCount == 1)
            #expect(try Data(contentsOf: url) == canonBefore)

            // Attempt 3 (healthy): sync succeeds, canonical + `.owned.tmp` cleanly removed, pending cancelled!
            if fileKind == "history" {
                _ = try store.clearHistory(deviceID: id)
            } else {
                _ = try store.clearBattery(deviceID: id)
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(store.pendingSaveCount == 0)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".swap.tmp") }))
        }

        // 2) Rollback re-tag directory-sync barrier (`M5c` identical-byte `0644` + `failNextDisplacedChmod` + `failNextDirFsync`):
        //    skips destructive unlink of `.rollback.tmp` when dir fsync fails, stays retryable with zero protection,
        //    and recovers cleanly on both immediate retry and reopened sweep!
        for mode in ["immediateRetry", "reopenSweep"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r18-rollback-dirfsync-\(mode)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            store.failNextDisplacedChmod = true
            store.failNextDirFsync = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable rollback dir-fsync warning error")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("rollback cleanup warning"))
                #expect(err.localizedDescription.contains("directory synchronization failed"))
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try Data(contentsOf: url) == origB1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

            if mode == "immediateRetry" {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                var st = stat()
                #expect(lstat(url.path, &st) == 0)
                #expect((st.st_mode & 0o777) == 0o600)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
            } else {
                let reopened = MetricsStore(baseDirectory: dir)
                let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(sweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
                let _ = utc
            }
        }
    }

    // MARK: - 24. Round 19 Inode Forwarding, Failed-Fsync Salt Hard-Link, and Unreadable-Canonical Clear Sync Proofs (A-S3-54, A-S3-58, A-S3-59, N-S3-R18-01..02)

    @Test("R19-1: Failed salt fsync followed by hard link to salt.key during error cleanup stays rejected until safe replacement (A-S3-54, N-S3-R18-02)")
    func failedSaltFsyncHardLinkDuringCleanupStaysRejected() throws {
        let addr = "AA:BB:CC:DD:EE:66"
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let saltURL = dir.appendingPathComponent("salt.key")

        final class PathBox: @unchecked Sendable {
            private let lock = NSLock()
            private var path: String?
            func set(_ p: String) { lock.withLock { path = p } }
            func get() -> String? { lock.withLock { path } }
        }
        let stageBox = PathBox()

        store.failNextFsync = true
        store.beforeErrorCleanupHook = { targetURL, name in
            guard targetURL == saltURL else { return }
            let stagePath = dir.appendingPathComponent(name).path
            stageBox.set(stagePath)
            _ = link(stagePath, saltURL.path)
        }

        // 1) Initial lookup fails fsync + cleanup detects st_nlink == 2 and records createdSaltIdentity!
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected integrity failure when salt stage is hard-linked to salt.key during fsync cleanup")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }
        store.beforeErrorCleanupHook = nil
        #expect(FileManager.default.fileExists(atPath: saltURL.path))

        // 2) Same-store retry with BOTH links present MUST reject!
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected repeated rejection with both links present")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 3) Unlink only the staging link (leaving `st_nlink == 1` on `salt.key`) -> MUST STILL reject!
        let stagePath = try #require(stageBox.get())
        try FileManager.default.removeItem(atPath: stagePath)
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected repeated rejection when only canonical salt.key link remains")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 4) Safe replacement (removing compromised `salt.key`) recovers cleanly and matches fresh store!
        try FileManager.default.removeItem(at: saltURL)
        let recovered = try store.deviceID(forRawAddress: addr)
        let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
        #expect(recovered == fresh)
    }

    @Test("R19-2: Late same-content canonical inode replacement inside afterFinalCleanupDigestHook fails closed across sweep, retry save, and error cleanup (A-S3-58, N-S3-R18-01)")
    func lateSameContentCanonicalInodeSwapFailsClosed() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        for pathKind in ["sweep", "retrySave", "initialRenameCleanup"] {
            for extStyle in ["chmod0644", "hardLink"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r19-inoswap-\(pathKind)-\(extStyle)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origB1 = try Data(contentsOf: url)
                let extraLink = dir.appendingPathComponent("late-ext-link.json")
                #expect(chmod(url.path, 0o644) == 0)

                if pathKind != "initialRenameCleanup" {
                    store.interruptAtStage = .beforeSwap
                    #expect(throws: MetricsStoreError.self) {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    }
                    store.interruptAtStage = nil
                }

                let swapCanonicalInode: @Sendable (URL, String) -> Void = { targetURL, _ in
                    guard targetURL == url else { return }
                    let replacement = devDir.appendingPathComponent("ext-new-inode.tmp")
                    try? origB1.write(to: replacement)
                    _ = chmod(replacement.path, extStyle == "chmod0644" ? 0o644 : 0o600)
                    if extStyle == "hardLink" {
                        _ = link(replacement.path, extraLink.path)
                    }
                    _ = rename(replacement.path, url.path)
                }

                if pathKind == "sweep" {
                    let reopened = MetricsStore(baseDirectory: dir)
                    reopened.afterFinalCleanupDigestHook = swapCanonicalInode
                    let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    reopened.afterFinalCleanupDigestHook = nil
                    #expect(!sweep.errors.isEmpty)
                    #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                } else {
                    if pathKind == "initialRenameCleanup" {
                        store.failNextInitialStageRename = true
                    }
                    store.afterFinalCleanupDigestHook = swapCanonicalInode
                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        Issue.record("Expected integrity failure on late canonical inode swap (\(pathKind)/\(extStyle))")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    store.afterFinalCleanupDigestHook = nil
                    #expect(store.protectionError(for: .history(deviceID: id)) != nil)
                }

                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }
        }
    }

    @Test("R19-3: Unreadable canonical file after failed promotion sync still enforces .owned.tmp directory-sync barrier before explicit clear (A-S3-59)")
    func unreadableCanonicalStillEnforcesOwnedResidueSyncBarrier() throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let seg1 = DischargeSegment(recordedAt: now.addingTimeInterval(-7200), durationSeconds: 3600, dropPercent: 10)
        let seg2 = DischargeSegment(recordedAt: now.addingTimeInterval(-3600), durationSeconds: 1800, dropPercent: 5)

        for fileKind in ["history", "battery"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r19-unreadable-clear-\(fileKind)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            try store.saveBattery(BatteryStoreFile(segments: [seg1], lastReading: nil), deviceID: id)
            store.failNextCleanupUnlink = true
            if fileKind == "history" {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            } else {
                try store.saveBattery(BatteryStoreFile(segments: [seg1, seg2], lastReading: nil), deviceID: id)
            }
            let url = fileKind == "history" ? store.historyURL(for: id) : store.batteryURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let kind: MetricsDataKind = fileKind == "history" ? .history(deviceID: id) : .battery(deviceID: id)
            defer { _ = chmod(url.path, 0o600) }

            // Attempt 1: promotion dir-fsync fails -> `.owned.tmp` left on disk, canonical untouched!
            store.failNextDirFsync = true
            do {
                if fileKind == "history" {
                    _ = try store.clearHistory(deviceID: id)
                } else {
                    _ = try store.clearBattery(deviceID: id)
                }
                Issue.record("Expected retryable promotion dir-fsync failure (\(fileKind))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".owned.tmp") })

            // Make canonical unreadable (`0000`) so `try? readRegularFile(...)` returns `nil`, then inject dir-fsync failure again!
            #expect(chmod(url.path, 0o000) == 0)
            store.failNextDirFsync = true
            do {
                if fileKind == "history" {
                    _ = try store.clearHistory(deviceID: id)
                } else {
                    _ = try store.clearBattery(deviceID: id)
                }
                Issue.record("Expected retryable pre-clear owned-residue sync barrier failure despite unreadable canonical (\(fileKind))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("directory synchronization failed"))
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(FileManager.default.fileExists(atPath: url.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".owned.tmp") })

            // Healthy retry: directory sync succeeds -> unreadable canonical AND `.owned.tmp` cleanly removed!
            if fileKind == "history" {
                _ = try store.clearHistory(deviceID: id)
            } else {
                _ = try store.clearBattery(deviceID: id)
            }
            #expect(store.protectionError(for: kind) == nil)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".owned.tmp") || $0.hasSuffix(".swap.tmp") }))
        }
    }

    // MARK: - 25. Round 20 EEXIST Salt Rejection, Rollback Inode Binding, and Rollback Recovery Dir-Fsync Proofs (A-S3-54, A-S3-62, A-S3-63)

    @Test("R20-1: EEXIST staging-moved-onto-salt and failed-seal hard-linked concurrent salt both stay rejected across retries until safe replacement (A-S3-54)")
    func eexistSaltMovedStagingAndSealFailureHardLinkStayRejected() throws {
        let addr = "AA:BB:CC:DD:EE:67"

        // 1) After EEXIST, `beforeErrorCleanupHook` moves our own staging inode (`tempName`) directly onto `salt.key`:
        //    because `createdSaltIdentity` is rejected BEFORE cleanup, concurrent verification MUST reject it,
        //    same-store retry MUST reject it, and only a safe replacement recovers!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let placeholderSalt = Data((0..<32).map { UInt8(($0 * 19 + 1) & 0xFF) })

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                try? placeholderSalt.write(to: saltURL, options: .atomic)
                _ = chmod(saltURL.path, 0o600)
            }
            store.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURL else { return }
                let stagePath = dir.appendingPathComponent(name).path
                _ = rename(stagePath, saltURL.path)
            }

            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected integrity failure when EEXIST cleanup moves created staging inode onto salt.key")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeCommitHook = nil
            store.beforeErrorCleanupHook = nil

            // Same-store retry MUST still reject the moved created inode!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection on same-store retry for moved staging inode")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Safe replacement recovers cleanly and matches fresh store!
            try FileManager.default.removeItem(at: saltURL)
            let recovered = try store.deviceID(forRawAddress: addr)
            let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recovered == fresh)
        }

        // 2) EEXIST + concurrent hard-linked `salt.key` + tampered staging + failed conflict seal (`failNextConflictRename = true`):
        //    concurrent salt verification MUST still run and reject/record the hard-linked concurrent inode
        //    so same-store retries (with both links or after unlinking the extra link) stay rejected until safe replacement!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let extraLink = dir.appendingPathComponent("salt-concurrent-seal-link.key")
            let concurrentSalt = Data((0..<32).map { UInt8(($0 * 23 + 3) & 0xFF) })
            let extTamper = Data("tampered-salt-stage".utf8)

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                try? concurrentSalt.write(to: saltURL, options: .atomic)
                _ = chmod(saltURL.path, 0o600)
                _ = link(saltURL.path, extraLink.path)
            }
            store.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURL else { return }
                let stageURL = dir.appendingPathComponent(name)
                if let fd = Optional(open(stageURL.path, O_RDWR)), fd >= 0 {
                    _ = ftruncate(fd, 0)
                    _ = lseek(fd, 0, SEEK_SET)
                    extTamper.withUnsafeBytes { raw in
                        if let base = raw.baseAddress { _ = write(fd, base, raw.count) }
                    }
                    close(fd)
                }
            }
            store.failNextConflictRename = true

            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected integrity failure for concurrent hard-linked salt + failed conflict seal")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("multiple hard links"))
                #expect(err.localizedDescription.contains("conflict seal failed"))
            }
            store.beforeCommitHook = nil
            store.beforeErrorCleanupHook = nil

            // Retry with BOTH links present -> STILL rejected!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection with both links present after failed conflict seal")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Unlink extra link only -> STILL rejected because compromised inode was recorded!
            try FileManager.default.removeItem(at: extraLink)
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection after removing only extra link")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Safe replacement recovers cleanly!
            try FileManager.default.removeItem(at: saltURL)
            let recovered = try store.deviceID(forRawAddress: addr)
            let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recovered == fresh)
            #expect(recovered != DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: concurrentSalt))
        }

        // 3) EEXIST with copied generated salt bytes placed at `salt.key` on a distinct private single-link inode (A-S3-79):
        //    MUST fail closed without caching, reject on same-store retry, and recover on distinct valid salt!
        do {
            final class BoolBox: @unchecked Sendable {
                private let lock = NSLock()
                private var value = false
                func set(_ v: Bool) { lock.withLock { value = v } }
                func get() -> Bool { lock.withLock { value } }
            }
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let plantedCopied = BoolBox()

            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                guard let writeTmp = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
                    .first(where: { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".write.tmp") }) else { return }
                guard let generatedBytes = try? Data(contentsOf: dir.appendingPathComponent(writeTmp)) else { return }
                let copyTmp = dir.appendingPathComponent("eexist-copied-salt.tmp")
                guard (try? generatedBytes.write(to: copyTmp)) != nil else { return }
                guard chmod(copyTmp.path, 0o600) == 0 else { return }
                guard rename(copyTmp.path, saltURL.path) == 0 else { return }
                plantedCopied.set(true)
            }

            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected integrity failure when EEXIST concurrent salt carries copied generated bytes")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("copied generated salt bytes"))
            }
            store.beforeCommitHook = nil
            #expect(plantedCopied.get() == true)

            // Same-store retry MUST reject the copied-bytes concurrent inode!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected same-store retry to keep rejecting copied-bytes EEXIST salt inode")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Replacing with genuinely distinct valid private single-link salt recovers cleanly!
            let distinctSalt = Data((0..<32).map { UInt8(($0 * 53 + 7) & 0xFF) })
            let distinctTmp = dir.appendingPathComponent("eexist-distinct-salt.tmp")
            try distinctSalt.write(to: distinctTmp)
            #expect(chmod(distinctTmp.path, 0o600) == 0)
            #expect(rename(distinctTmp.path, saltURL.path) == 0)
            let derived = try store.deviceID(forRawAddress: addr)
            #expect(derived == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: distinctSalt))
        }
    }

    @Test("R20-2: Late identical-content canonical inode replacement fails closed across immediate rollback and reopened rollback recovery while retaining legacy 0644 control (A-S3-62)")
    func lateCanonicalInodeReplacementInRollbackAndRecoveryFailsClosed() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        for phase in ["immediateRollback", "reopenedRollbackSweep", "reopenedRollbackSave"] {
            for extStyle in ["chmod0644", "hardLink"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r20-rb-ino-\(phase)-\(extStyle)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origB1 = try Data(contentsOf: url)
                let extraLink = dir.appendingPathComponent("rb-late-ext-link.json")
                #expect(chmod(url.path, 0o644) == 0)

                let swapCanonicalInode: @Sendable (URL, String) -> Void = { targetURL, _ in
                    guard targetURL == url else { return }
                    let replacement = devDir.appendingPathComponent("rb-ext-new-inode.tmp")
                    try? origB1.write(to: replacement)
                    _ = chmod(replacement.path, extStyle == "chmod0644" ? 0o644 : 0o600)
                    if extStyle == "hardLink" {
                        _ = link(replacement.path, extraLink.path)
                    }
                    _ = rename(replacement.path, url.path)
                }

                if phase == "immediateRollback" {
                    store.failNextDisplacedChmod = true
                    store.afterFinalCleanupDigestHook = swapCanonicalInode
                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        Issue.record("Expected integrity failure on late canonical inode swap during immediate rollback (\(extStyle))")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    store.afterFinalCleanupDigestHook = nil
                    #expect(store.protectionError(for: .history(deviceID: id)) != nil)
                } else {
                    // Leave `.rollback.tmp` on disk via `failNextDisplacedChmod` + `failNextCleanupUnlink`
                    store.failNextDisplacedChmod = true
                    store.failNextCleanupUnlink = true
                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        Issue.record("Expected initial retryable rollback warning")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == false)
                    }
                    #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                    #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

                    if phase == "reopenedRollbackSweep" {
                        let reopened = MetricsStore(baseDirectory: dir)
                        reopened.afterFinalCleanupDigestHook = swapCanonicalInode
                        let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                        reopened.afterFinalCleanupDigestHook = nil
                        #expect(!sweep.errors.isEmpty)
                        #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                    } else {
                        let reopened = MetricsStore(baseDirectory: dir)
                        _ = try reopened.loadHistory(deviceID: id)
                        reopened.afterFinalCleanupDigestHook = swapCanonicalInode
                        do {
                            try reopened.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                            Issue.record("Expected integrity failure on late canonical inode swap during reopened rollback save recovery (\(extStyle))")
                        } catch let err as MetricsStoreError {
                            #expect(err.isIntegrityFailure == true)
                        }
                        reopened.afterFinalCleanupDigestHook = nil
                        #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                    }
                }

                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }
        }

        // Intact legacy 0644 control: immediate rollback stays retryable and retry succeeds with 0600!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r20-rb-legacy-control"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            #expect(chmod(url.path, 0o644) == 0)

            store.failNextDisplacedChmod = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable rollback on intact legacy 0644 control")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            var st = stat()
            #expect(lstat(url.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o600)
        }
    }

    @Test("R20-3: Repeated directory fsync failures preserve .rollback.tmp across both save recovery and reopened sweep until healthy sync succeeds (A-S3-63)")
    func repeatedDirFsyncFailuresPreserveRollbackResidueAcrossSaveAndSweep() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for recoveryPath in ["save", "sweep"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r20-rb-dirfsync-\(recoveryPath)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)

            // Attempt 1: rollback re-tag dir-fsync fails -> `.rollback.tmp` preserved!
            store.failNextDisplacedChmod = true
            store.failNextDirFsync = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable rollback re-tag dir-fsync failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

            // Attempt 2: repeat dir-fsync failure during save OR reopened sweep -> `.rollback.tmp` MUST remain preserved!
            if recoveryPath == "save" {
                store.failNextDirFsync = true
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    Issue.record("Expected retryable rollback recovery dir-fsync failure on save")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                    #expect(err.localizedDescription.contains("directory synchronization failed"))
                }
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                #expect(try Data(contentsOf: url) == origB1)
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

                // Healthy Attempt 3: sync succeeds -> `.rollback.tmp` removed and `b2` committed cleanly!
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
                #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
            } else {
                let reopened = MetricsStore(baseDirectory: dir)
                reopened.failNextDirFsync = true
                let failedSweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(failedSweep.errors.contains { $0.contains("directory synchronization failed") })
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(try Data(contentsOf: url) == origB1)
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })

                // Healthy Attempt 3: sweep sync succeeds -> `.rollback.tmp` removed cleanly and store stays writable!
                let healthySweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                #expect(healthySweep.errors.isEmpty)
                #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
                #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
                try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
            }
        }
    }

    // MARK: - 26. Round 21 Salt Absence Retention, ReplaceWrite Inode Binding, Restored Single-Link Enforcement, and Displaced Inode Binding (A-S3-64, A-S3-65, A-S3-66, A-S3-67)

    @Test("R21-1: Failed salt fsync after observed absence rejects a separately published hard-linked salt across retries until safe replacement while preserving pre-existing legacy salt (A-S3-64)")
    func failedSaltFsyncRetainsSingleLinkRequirementAgainstSeparateHardLinkedSalt() throws {
        let addr = "AA:BB:CC:DD:EE:68"

        // 1) Store observes absent `salt.key`, creation fails at `failNextFsync`, and a separate hard-linked
        //    0600 `salt.key` is published during error cleanup: retries MUST reject it both with both links
        //    and after removing only the extra link, recovering only after safe replacement!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let extraLink = dir.appendingPathComponent("salt-separate-hardlink.key")
            let separateSalt = Data((0..<32).map { UInt8(($0 * 29 + 7) & 0xFF) })

            store.failNextFsync = true
            store.beforeErrorCleanupHook = { targetURL, _ in
                guard targetURL == saltURL else { return }
                try? separateSalt.write(to: saltURL, options: .atomic)
                _ = chmod(saltURL.path, 0o600)
                _ = link(saltURL.path, extraLink.path)
            }

            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected initial fsync failure during salt creation")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            store.beforeErrorCleanupHook = nil

            // Retry #1 (both links present): MUST reject and record the separate hard-linked inode!
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected integrity failure for separately published hard-linked salt after observed absence")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("multiple hard links"))
            }

            // Retry #2 (extra link removed, compromised inode still at `salt.key`): MUST STILL reject!
            try FileManager.default.removeItem(at: extraLink)
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected repeated rejection after removing only extra link")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }

            // Safe replacement (new private single-link inode) recovers cleanly!
            try FileManager.default.removeItem(at: saltURL)
            let recovered = try store.deviceID(forRawAddress: addr)
            let fresh = try MetricsStore(baseDirectory: dir).deviceID(forRawAddress: addr)
            #expect(recovered == fresh)
            #expect(recovered != DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: separateSalt))
        }

        // 2) Control: genuinely pre-existing legacy private salt (present BEFORE store observes absence) still loads!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let saltURL = dir.appendingPathComponent("salt.key")
            let legacyLink = dir.appendingPathComponent("salt-legacy-backup.key")
            let legacySalt = Data((0..<32).map { UInt8(($0 * 31 + 5) & 0xFF) })
            try legacySalt.write(to: saltURL, options: .atomic)
            #expect(chmod(saltURL.path, 0o600) == 0)
            #expect(link(saltURL.path, legacyLink.path) == 0)

            let store = MetricsStore(baseDirectory: dir)
            let derived = try store.deviceID(forRawAddress: addr)
            #expect(derived == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: legacySalt))
        }
    }

    @Test("R21-2: Interrupted .beforeCommit replacement staging (5-part inode-bound and legacy 3-part) rejects late identical-content canonical inode replacement across save and reopened sweep (A-S3-65, A-S3-85)")
    func beforeCommitReplaceWriteRejectsLateCanonicalInodeSwapAcrossSaveAndSweep() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for nameFormat in ["inodeBound", "legacy3Part"] {
            for recoveryPath in ["save", "sweep"] {
                for extStyle in ["chmod0644", "hardLink"] {
                    let dir = try makeTempMetricsDirectory()
                    defer { try? FileManager.default.removeItem(at: dir) }
                    let store = MetricsStore(baseDirectory: dir)
                    let id = "dev-r21-rw-\(nameFormat)-\(recoveryPath)-\(extStyle)"
                    try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                        MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                    ]))
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    let url = store.historyURL(for: id)
                    let devDir = url.deletingLastPathComponent()
                    let origB1 = try Data(contentsOf: url)
                    let extraLink = dir.appendingPathComponent("rw-late-ext-link.json")
                    #expect(chmod(url.path, 0o644) == 0)

                    // Interrupt before commit to leave `.replaceWrite` `.write.tmp` on disk!
                    store.interruptAtStage = .beforeCommit
                    do {
                        try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                        Issue.record("Expected simulated beforeCommit interruption")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == false)
                    }
                    store.interruptAtStage = nil

                    let stagedFiles = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".write.tmp") }
                    #expect(stagedFiles.count == 1)
                    let origStagedName = stagedFiles[0]
                    #expect(origStagedName.contains(".i"))
                    #expect(origStagedName.contains(".s"))
                    let stagedBytes = try Data(contentsOf: devDir.appendingPathComponent(origStagedName))

                    if nameFormat == "legacy3Part" {
                        // Strip `.i<origIno>.s<createdIno>` segments to simulate a legacy 3-part `.replaceWrite` file.
                        let prefix = ".history.json."
                        let suffix = ".write.tmp"
                        let middle = String(origStagedName.dropFirst(prefix.count).dropLast(suffix.count))
                        let parts = middle.split(separator: ".")
                        #expect(parts.count == 5)
                        let legacyName = "\(prefix)\(parts[0]).\(parts[1]).\(parts[2])\(suffix)"
                        try FileManager.default.moveItem(
                            at: devDir.appendingPathComponent(origStagedName),
                            to: devDir.appendingPathComponent(legacyName)
                        )
                    }

                    let swapCanonicalInode: @Sendable (URL, String) -> Void = { targetURL, _ in
                        guard targetURL == url else { return }
                        let replacement = devDir.appendingPathComponent("rw-ext-new-inode.tmp")
                        try? origB1.write(to: replacement)
                        _ = chmod(replacement.path, extStyle == "chmod0644" ? 0o644 : 0o600)
                        if extStyle == "hardLink" {
                            _ = link(replacement.path, extraLink.path)
                        }
                        _ = rename(replacement.path, url.path)
                    }

                    let reopened = MetricsStore(baseDirectory: dir)
                    if recoveryPath == "sweep" {
                        reopened.afterFinalCleanupDigestHook = swapCanonicalInode
                        let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                        reopened.afterFinalCleanupDigestHook = nil
                        #expect(!sweep.errors.isEmpty)
                        #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                    } else {
                        _ = try reopened.loadHistory(deviceID: id)
                        reopened.afterFinalCleanupDigestHook = swapCanonicalInode
                        do {
                            try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                            Issue.record("Expected integrity failure on late canonical inode swap during .replaceWrite save recovery")
                        } catch let err as MetricsStoreError {
                            #expect(err.isIntegrityFailure == true)
                        }
                        reopened.afterFinalCleanupDigestHook = nil
                        #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                    }

                    let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(conflicts.count == 1)
                    #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == stagedBytes)
                }
            }
        }

        // Control: intact single-link legacy 0644 file recovers cleanly across both sweep and save!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-rw-control"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            #expect(chmod(url.path, 0o644) == 0)

            store.interruptAtStage = .beforeCommit
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected beforeCommit interruption")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            store.interruptAtStage = nil

            let reopened = MetricsStore(baseDirectory: dir)
            let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
            #expect(sweep.errors.isEmpty)
            #expect(reopened.protectionError(for: .history(deviceID: id)) == nil)
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".write.tmp") || $0.hasSuffix(".conflict.stage.tmp") }))
            try reopened.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b2])
        }
    }

    @Test("R21-3: Adding a hard link to the restored original inode fails closed across immediate rollback, reopened recovery, and automatic-removal rollback while retaining single-link 0644 control (A-S3-66)")
    func hardLinkAddedToRestoredOriginalInodeFailsClosed() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        // 1) Immediate rollback, reopened rollback sweep, and reopened rollback save: link directly to `url` (same inode!)
        for phase in ["immediateRollback", "reopenedRollbackSweep", "reopenedRollbackSave"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-hl-orig-\(phase)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            let extraLink = dir.appendingPathComponent("same-inode-extra-link.json")
            #expect(chmod(url.path, 0o644) == 0)

            let addHardLinkToSameInode: @Sendable (URL, String) -> Void = { targetURL, _ in
                guard targetURL == url else { return }
                _ = link(url.path, extraLink.path)
            }

            if phase == "immediateRollback" {
                store.failNextDisplacedChmod = true
                store.afterFinalCleanupDigestHook = addHardLinkToSameInode
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    Issue.record("Expected integrity failure when hard link is added to restored original inode during immediate rollback")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.afterFinalCleanupDigestHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            } else {
                store.failNextDisplacedChmod = true
                store.failNextCleanupUnlink = true
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    Issue.record("Expected initial retryable rollback warning")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                }
                #expect(store.protectionError(for: .history(deviceID: id)) == nil)

                let reopened = MetricsStore(baseDirectory: dir)
                if phase == "reopenedRollbackSweep" {
                    reopened.afterFinalCleanupDigestHook = addHardLinkToSameInode
                    let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    reopened.afterFinalCleanupDigestHook = nil
                    #expect(!sweep.errors.isEmpty)
                    #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                } else {
                    _ = try reopened.loadHistory(deviceID: id)
                    reopened.afterFinalCleanupDigestHook = addHardLinkToSameInode
                    do {
                        try reopened.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        Issue.record("Expected integrity failure when hard link is added to restored original inode during reopened rollback save")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    reopened.afterFinalCleanupDigestHook = nil
                    #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                }
            }

            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
        }

        // 2) Automatic-removal rollback: add hard link directly to staged original inode right before `restoreOrMarkConflict`
        //    so `RENAME_EXCL` restores the exact original inode (`expectedTarget.ino`) with `st_nlink == 2` -> MUST fail closed!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-hl-rm-rollback"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let extraLink = dir.appendingPathComponent("rm-rollback-same-inode-link.json")
            #expect(chmod(url.path, 0o644) == 0)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            store.failNextDisplacedChmod = true
            store.beforeRemoveRollbackHook = { targetURL in
                guard targetURL == url else { return }
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: devDir.path),
                   let staged = entries.first(where: { $0.hasSuffix(".remove.tmp") }) {
                    _ = link(devDir.appendingPathComponent(staged).path, extraLink.path)
                }
            }
            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure when hard link is added to original inode during automatic-removal rollback")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeRemoveRollbackHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
        }

        // 3) Single-link legacy 0644 control for automatic-removal rollback: stays retryable and retry succeeds!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-hl-rm-control"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            #expect(chmod(url.path, 0o644) == 0)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            store.failNextDisplacedChmod = true
            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected retryable error on single-link 0644 automatic-removal rollback control")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
            }
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("R21-4: Substituting an identical-content 0644 staging inode during beforeTrustAdvanceHook preserves its bytes and permissions, protects the file, and reports accurate commit status for replacement and automatic removal (A-S3-67)")
    func substitutedIdenticalContentDisplacedInodeIsPreservedUntouched() throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        final class InoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ino_t = 0
            func set(_ v: ino_t) { lock.withLock { value = v } }
            func get() -> ino_t { lock.withLock { value } }
        }

        // 1) Replacement (`atomicPrivateWrite` on index.json with commit receipt):
        //    Substitute `.swap.tmp` with an identical-content 0644 inode during `beforeTrustAdvanceHook(.replace)` ->
        //    MUST NOT fchmod or unlink it; MUST roll back to restore it untouched (0644), protect index.json,
        //    and reject commit receipt (calibrationNoticeShown stays false on disk)!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-sub-replace"
            let idx1 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: false, createdAt: now, lastSeenAt: now)
            ])
            let idx2 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: true, createdAt: now, lastSeenAt: now)
            ])
            try store.saveIndex(idx1)
            let indexURL = dir.appendingPathComponent("index.json")
            let origIdx1 = try Data(contentsOf: indexURL)
            #expect(chmod(indexURL.path, 0o644) == 0)

            let substitutedIno = InoBox()
            store.beforeTrustAdvanceHook = { action in
                guard case .replace(let u) = action, u == indexURL else { return }
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
                      let swapName = entries.first(where: { $0.hasPrefix(".index.json.") && $0.hasSuffix(".swap.tmp") }) else { return }
                let replacement = dir.appendingPathComponent("ext-sub-index-0644.tmp")
                try? origIdx1.write(to: replacement)
                _ = chmod(replacement.path, 0o644)
                var st = stat()
                if lstat(replacement.path, &st) == 0 {
                    substitutedIno.set(st.st_ino)
                }
                _ = rename(replacement.path, dir.appendingPathComponent(swapName).path)
            }

            do {
                _ = try store.commitIndexWithOutcome(idx2)
                Issue.record("Expected integrity failure on substituted displaced 0644 staging inode")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(store.protectionError(for: .index) != nil)
            let expectedSubIno = substitutedIno.get()
            #expect(expectedSubIno != 0)
            var liveSt = stat()
            #expect(lstat(indexURL.path, &liveSt) == 0)
            #expect(liveSt.st_ino == expectedSubIno)
            #expect((liveSt.st_mode & 0o777) == 0o644)
            #expect(try Data(contentsOf: indexURL) == origIdx1)
            #expect(try MetricsStore(baseDirectory: dir).loadIndex().devices.first?.calibrationNoticeShown == false)
        }

        // 2) Replacement with `beforeCommitHook` identical-content 0644 substitution on canonical history.json
        //    (verifies pre-swap external inode replacement is also caught before fchmod or unlink):
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-sub-precommit"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)
            let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

            let substitutedIno = InoBox()
            store.beforeCommitHook = { action in
                guard case .replace(let u) = action, u == url else { return }
                let replacement = devDir.appendingPathComponent("ext-sub-precommit-0644.tmp")
                try? origB1.write(to: replacement)
                _ = chmod(replacement.path, 0o644)
                var st = stat()
                if lstat(replacement.path, &st) == 0 {
                    substitutedIno.set(st.st_ino)
                }
                _ = rename(replacement.path, url.path)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure when canonical inode is swapped with identical-content 0644 file before commit")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeCommitHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            let expectedSubIno = substitutedIno.get()
            #expect(expectedSubIno != 0)
            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == expectedSubIno)
            #expect((liveSt.st_mode & 0o777) == 0o644)
            #expect(try Data(contentsOf: url) == origB1)
        }

        // 3) Automatic removal (`atomicPrivateRemove` via `removeIfEmpty: true`):
        //    Substitute `.remove.tmp` with identical-content 0644 inode during `beforeTrustAdvanceHook(.remove)` ->
        //    MUST NOT fchmod or unlink it; MUST restore it to `history.json` untouched (0644), protect file, and fail!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r21-sub-remove"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origB1 = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            let substitutedIno = InoBox()
            store.beforeTrustAdvanceHook = { action in
                guard case .remove(let u) = action, u == url else { return }
                guard let entries = try? FileManager.default.contentsOfDirectory(atPath: devDir.path),
                      let stagedName = entries.first(where: { $0.hasPrefix(".history.json.") && $0.hasSuffix(".remove.tmp") }) else { return }
                let replacement = devDir.appendingPathComponent("ext-sub-remove-0644.tmp")
                try? origB1.write(to: replacement)
                _ = chmod(replacement.path, 0o644)
                var st = stat()
                if lstat(replacement.path, &st) == 0 {
                    substitutedIno.set(st.st_ino)
                }
                _ = rename(replacement.path, devDir.appendingPathComponent(stagedName).path)
            }

            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure on substituted 0644 staging inode during automatic removal")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeTrustAdvanceHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            let expectedSubIno = substitutedIno.get()
            #expect(expectedSubIno != 0)
            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == expectedSubIno)
            #expect((liveSt.st_mode & 0o777) == 0o644)
            #expect(try Data(contentsOf: url) == origB1)
        }
    }

    // MARK: - 27. Round 22 Rollback Created-Inode Binding, Post-Publish Salt Identity, Pre-Trust Displaced Content Stability, Strict 4-Part ReplaceWrite, and Closed-Temp Creation Identity (A-S3-68, N-S3-R21-01, N-S3-R21-02, A-S3-69, A-S3-70, A-S3-71)

    @Test("R22-1: Rollback rejects identical-byte replacement on a distinct 0600/0644/hard-linked inode across both beforeRollbackCheckHook and beforeRollbackSwapHook, keeping latest external writer at canonical path (A-S3-68, N-S3-R21-01)")
    func rollbackPreservesIdenticalByteExternalReplacementOnDistinctInode() throws {
        final class InoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ino_t = 0
            func set(_ v: ino_t) { lock.withLock { value = v } }
            func get() -> ino_t { lock.withLock { value } }
        }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        // 1) Two-writer rollback race with IDENTICAL replacement bytes on a distinct 0600 inode (extending E):
        //    Writer 1 replaces canonical with ext1 during beforeCommitHook; Writer 2 replaces canonical with exact
        //    B2 bytes on a distinct 0600 inode during beforeRollbackSwapHook -> BOTH ext1 and Writer 2 survive,
        //    and Writer 2's inode retains the canonical path!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r22-twowriter-ident"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            // Capture exact serialized B2 bytes using an isolated scratch store.
            let refDir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: refDir) }
            let refStore = MetricsStore(baseDirectory: refDir)
            try refStore.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
            let exactB2Bytes = try Data(contentsOf: refStore.historyURL(for: id))
            let extPayload1 = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":444}],"schemaVersion":1}"#.utf8)

            let writer2Ino = InoBox()
            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    try? extPayload1.write(to: u, options: .atomic)
                }
            }
            store.beforeRollbackSwapHook = { u in
                guard u == url else { return }
                let tmp = devDir.appendingPathComponent("writer2-ident-0600.tmp")
                try? exactB2Bytes.write(to: tmp)
                _ = chmod(tmp.path, 0o600)
                var st = stat()
                if lstat(tmp.path, &st) == 0 { writer2Ino.set(st.st_ino) }
                _ = rename(tmp.path, u.path)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure on two-writer identical-bytes rollback race")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeCommitHook = nil
            store.beforeRollbackSwapHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == writer2Ino.get())
            #expect((liveSt.st_mode & 0o777) == 0o600)
            #expect(try Data(contentsOf: url) == exactB2Bytes)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == extPayload1)
        }

        // 2) `failNextDisplacedChmod` identical-byte rollback across BOTH hooks and ALL 3 styles (0600, 0644, hardLink):
        for hookKind in ["beforeCheck", "beforeSwap"] {
            for extStyle in ["mode0600", "mode0644", "hardLink"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r22-rb-\(hookKind)-\(extStyle)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origB1 = try Data(contentsOf: url)
                let extraLink = dir.appendingPathComponent("rb-ext-extra-link.json")
                #expect(chmod(url.path, 0o644) == 0)

                let extIno = InoBox()
                let plantExt: @Sendable (URL) -> Void = { u in
                    guard u == url else { return }
                    let tmp = devDir.appendingPathComponent("rb-ext-\(extStyle).tmp")
                    try? origB1.write(to: tmp)
                    _ = chmod(tmp.path, extStyle == "mode0644" ? 0o644 : 0o600)
                    if extStyle == "hardLink" {
                        _ = link(tmp.path, extraLink.path)
                    }
                    var st = stat()
                    if lstat(tmp.path, &st) == 0 { extIno.set(st.st_ino) }
                    _ = rename(tmp.path, u.path)
                }

                store.failNextDisplacedChmod = true
                if hookKind == "beforeCheck" {
                    store.beforeRollbackCheckHook = plantExt
                } else {
                    store.beforeRollbackSwapHook = plantExt
                }

                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    Issue.record("Expected integrity failure when distinct external inode replaces canonical during rollback (\(hookKind), \(extStyle))")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.beforeRollbackCheckHook = nil
                store.beforeRollbackSwapHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                var liveSt = stat()
                #expect(lstat(url.path, &liveSt) == 0)
                #expect(liveSt.st_ino == extIno.get())
                #expect((liveSt.st_mode & 0o777) == (extStyle == "mode0644" ? 0o644 : 0o600))
                #expect(try Data(contentsOf: url) == origB1)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }
        }
    }

    @Test("R22-2: Post-publish salt.key inode swap with copied identical bytes rejects both created and substituted inodes while allowing distinct valid substitute retry (N-S3-R21-02, N-S3-R22-01, A-S3-75)")
    func postPublishSaltCopiedIdenticalBytesRejectsBothInodesAndAllowsDistinctSubstitute() throws {
        final class BoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            func get() -> Bool { lock.withLock { value } }
        }

        let addr = "AA:BB:CC:DD:EE:69"
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let saltURL = dir.appendingPathComponent("salt.key")
        let stolenLink = dir.appendingPathComponent("stolen-created-salt.key")
        let hookSucceeded = BoolBox()

        store.beforeSaltPublishVerifyHook = { u in
            guard u == saltURL else { return }
            guard let copied = try? Data(contentsOf: saltURL) else { return }
            guard link(saltURL.path, stolenLink.path) == 0 else { return }
            let replacement = dir.appendingPathComponent("sub-salt-same-bytes.tmp")
            guard (try? copied.write(to: replacement)) != nil else { return }
            guard chmod(replacement.path, 0o600) == 0 else { return }
            guard rename(replacement.path, saltURL.path) == 0 else { return }
            hookSucceeded.set(true)
        }

        // 1) Initial lookup fails closed without caching when newly published inode is replaced with copied bytes.
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected integrity failure when newly published salt.key inode is replaced with identical bytes")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }
        store.beforeSaltPublishVerifyHook = nil
        #expect(hookSucceeded.get() == true)

        // 2) Retrying while the substituted identical-bytes inode still occupies `salt.key` MUST reject it (N-S3-R22-01)!
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected copied identical-bytes substitute inode to stay rejected on retry")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 3) Moving the stolen original `createdSaltIdentity` back onto `salt.key` (single-link) MUST also reject it!
        #expect(rename(stolenLink.path, saltURL.path) == 0)
        do {
            _ = try store.deviceID(forRawAddress: addr)
            Issue.record("Expected stolen created salt inode to remain rejected when moved back onto salt.key")
        } catch let err as MetricsStoreError {
            #expect(err.isIntegrityFailure == true)
        }

        // 4) Replacing `salt.key` with a genuinely DISTINCT valid private single-link salt succeeds on retry (A-S3-75)!
        let distinctSalt = Data((0..<32).map { UInt8(($0 * 41 + 19) & 0xFF) })
        let distinctTmp = dir.appendingPathComponent("distinct-valid-salt.tmp")
        try distinctSalt.write(to: distinctTmp)
        #expect(chmod(distinctTmp.path, 0o600) == 0)
        #expect(rename(distinctTmp.path, saltURL.path) == 0)
        let distinctID = try store.deviceID(forRawAddress: addr)
        #expect(distinctID == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: distinctSalt))

        // 5) Fresh clean creation after removal still recovers consistently!
        let freshDir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let recoveredStore = MetricsStore(baseDirectory: freshDir)
        let recovered = try recoveredStore.deviceID(forRawAddress: addr)
        let fresh = try MetricsStore(baseDirectory: freshDir).deviceID(forRawAddress: addr)
        #expect(recovered == fresh)
    }

    @Test("R22-3: Pre-fchmod displaced mutations and canonical changes prevent fchmod and trust advancement across replacement and automatic removal (A-S3-69, A-S3-74, A-S3-78, A-S3-82)")
    func inPlaceWriteDuringAfterFinalDisplacedReadPreventsChmodAndTrustAdvancement() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let cal = Calendar(identifier: .gregorian)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        // 1) Replacement (`commitIndexWithOutcome` on 0644 index.json):
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r22-inplace-replace"
            let idx1 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: false, createdAt: now, lastSeenAt: now)
            ])
            let idx2 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: true, createdAt: now, lastSeenAt: now)
            ])
            try store.saveIndex(idx1)
            let indexURL = dir.appendingPathComponent("index.json")
            #expect(chmod(indexURL.path, 0o644) == 0)

            let extFD = open(indexURL.path, O_RDWR)
            #expect(extFD >= 0)
            defer { if extFD >= 0 { close(extFD) } }
            let extIdx = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 9, devices: [
                MetricsDeviceRecord(id: id, alias: "ExternalEdited", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: false, createdAt: now, lastSeenAt: now)
            ])
            let extModified = try BloodMetricsBridge.encodeIndexJSON(extIdx, label: "index.json")

            store.afterFinalDisplacedReadHook = { u in
                guard u == indexURL else { return }
                _ = lseek(extFD, 0, SEEK_SET)
                _ = ftruncate(extFD, 0)
                extModified.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        _ = write(extFD, base, ptr.count)
                    }
                }
            }

            do {
                _ = try store.commitIndexWithOutcome(idx2)
                Issue.record("Expected integrity failure on in-place displaced modification during afterFinalDisplacedReadHook")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.afterFinalDisplacedReadHook = nil
            #expect(store.protectionError(for: .index) != nil)

            // Untouched 0644 permissions, preserved modified external bytes, and NOT committed!
            var st = stat()
            #expect(lstat(indexURL.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o644)
            #expect(try Data(contentsOf: indexURL) == extModified)
            #expect(try MetricsStore(baseDirectory: dir).loadIndex().devices.first?.calibrationNoticeShown == false)
        }

        // 2) Automatic removal (`persistHistorySync(removeIfEmpty: true)` on 0644 history.json) during
        //    `afterFinalDisplacedReadHook` (failed-promotion catch path is proved directly in R23-2 part 2, A-S3-82):
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r22-inplace-rm-normal"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            #expect(chmod(url.path, 0o644) == 0)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            let extFD = open(url.path, O_RDWR)
            #expect(extFD >= 0)
            defer { if extFD >= 0 { close(extFD) } }
            let extModified = Data(#"{"buckets":[{"key":{"day":18,"hour":11,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":777}],"schemaVersion":1}"#.utf8)

            store.afterFinalDisplacedReadHook = { u in
                guard u == url else { return }
                _ = lseek(extFD, 0, SEEK_SET)
                _ = ftruncate(extFD, 0)
                extModified.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress {
                        _ = write(extFD, base, ptr.count)
                    }
                }
            }

            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure on in-place staged modification during automatic removal")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.afterFinalDisplacedReadHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            var st = stat()
            #expect(lstat(url.path, &st) == 0)
            #expect((st.st_mode & 0o777) == 0o644)
            #expect(try Data(contentsOf: url) == extModified)
        }

        // 3) Later boundary AFTER canonical/absence verification and immediately BEFORE `fchmod`
        //    (`afterPreChmodCanonicalVerifyHook`, A-S3-74, A-S3-78): test BOTH displaced mutations
        //    (in-place write, extra hard link) AND canonical changes (replacement, removal, mode widening,
        //    canonical recreation) across BOTH replacement (`commitIndexWithOutcome`) AND automatic removal
        //    (`persistHistorySync`), asserting untouched 0644 permissions, preserved payloads, protection,
        //    and accurate commit status!
        for mutation in ["inPlaceWrite", "hardLink", "canonicalReplaced", "canonicalRemoved", "canonicalChmod0644"] {
            // 3a) Replacement:
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r25-prechmod-replace-\(mutation)"
                let idx1 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: false, createdAt: now, lastSeenAt: now)
                ])
                let idx2 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: true, createdAt: now, lastSeenAt: now)
                ])
                try store.saveIndex(idx1)
                let indexURL = dir.appendingPathComponent("index.json")
                let origIdxBytes = try Data(contentsOf: indexURL)
                #expect(chmod(indexURL.path, 0o644) == 0)

                let extFD = open(indexURL.path, O_RDWR)
                #expect(extFD >= 0)
                defer { if extFD >= 0 { close(extFD) } }
                let extIdx = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 12, devices: [
                    MetricsDeviceRecord(id: id, alias: "PreChmodEdited", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, calibrationNoticeShown: false, createdAt: now, lastSeenAt: now)
                ])
                let extModified = try BloodMetricsBridge.encodeIndexJSON(extIdx, label: "index.json")
                let extraLink = dir.appendingPathComponent("prechmod-replace-link.json")

                store.afterPreChmodCanonicalVerifyHook = { u in
                    guard u == indexURL else { return }
                    switch mutation {
                    case "inPlaceWrite":
                        _ = lseek(extFD, 0, SEEK_SET)
                        _ = ftruncate(extFD, 0)
                        extModified.withUnsafeBytes { ptr in
                            if let base = ptr.baseAddress { _ = write(extFD, base, ptr.count) }
                        }
                    case "hardLink":
                        if let swap = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
                            .first(where: { $0.hasPrefix(".index.json.") && $0.hasSuffix(".swap.tmp") }) {
                            _ = link(dir.appendingPathComponent(swap).path, extraLink.path)
                        }
                    case "canonicalReplaced":
                        try? extModified.write(to: indexURL, options: .atomic)
                        _ = chmod(indexURL.path, 0o600)
                    case "canonicalRemoved":
                        try? FileManager.default.removeItem(at: indexURL)
                    default: // canonicalChmod0644
                        _ = chmod(indexURL.path, 0o644)
                    }
                }

                do {
                    _ = try store.commitIndexWithOutcome(idx2)
                    Issue.record("Expected direct integrity failure (uncommitted) for pre-fchmod \(mutation) during replacement")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.afterPreChmodCanonicalVerifyHook = nil
                #expect(store.protectionError(for: .index) != nil)

                if mutation == "inPlaceWrite" || mutation == "hardLink" {
                    var st = stat()
                    #expect(lstat(indexURL.path, &st) == 0)
                    #expect((st.st_mode & 0o777) == 0o644)
                    #expect(try Data(contentsOf: indexURL) == (mutation == "inPlaceWrite" ? extModified : origIdxBytes))
                    #expect(try MetricsStore(baseDirectory: dir).loadIndex().devices.first?.calibrationNoticeShown == false)
                } else {
                    // Canonical changed/lost at `afterPreChmodCanonicalVerifyHook`: displaced original MUST
                    // keep untouched 0644 permissions in `.conflict.stage.tmp`, and external canonical state
                    // MUST survive both same-store and reopened retention sweeps!
                    _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
                    let reopened = MetricsStore(baseDirectory: dir)
                    _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

                    let conflicts = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                        .filter { $0.hasPrefix(".index.json.") && $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(conflicts.count == 1)
                    let conflictURL = dir.appendingPathComponent(conflicts[0])
                    var cSt = stat()
                    #expect(lstat(conflictURL.path, &cSt) == 0)
                    #expect((cSt.st_mode & 0o777) == 0o644)
                    #expect(try Data(contentsOf: conflictURL) == origIdxBytes)

                    if mutation == "canonicalReplaced" {
                        #expect(try Data(contentsOf: indexURL) == extModified)
                        #expect(try reopened.loadIndex().devices.first?.calibrationNoticeShown == false)
                    } else if mutation == "canonicalRemoved" {
                        #expect(!FileManager.default.fileExists(atPath: indexURL.path))
                    } else {
                        var liveSt = stat()
                        #expect(lstat(indexURL.path, &liveSt) == 0)
                        #expect((liveSt.st_mode & 0o777) == 0o644)
                    }
                }
            }
        }

        for mutation in ["inPlaceWrite", "hardLink", "canonicalRecreated"] {
            // 3b) Automatic removal:
            do {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r25-prechmod-remove-\(mutation)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origBytes = try Data(contentsOf: url)
                #expect(chmod(url.path, 0o644) == 0)
                let gen = store.currentGeneration(for: .history(deviceID: id))

                let extFD = open(url.path, O_RDWR)
                #expect(extFD >= 0)
                defer { if extFD >= 0 { close(extFD) } }
                let extModified = Data(#"{"buckets":[{"key":{"day":18,"hour":13,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":779}],"schemaVersion":1}"#.utf8)
                let recreatedPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":881}],"schemaVersion":1}"#.utf8)
                let extraLink = dir.appendingPathComponent("prechmod-remove-link.json")

                store.afterPreChmodCanonicalVerifyHook = { u in
                    guard u == url else { return }
                    switch mutation {
                    case "inPlaceWrite":
                        _ = lseek(extFD, 0, SEEK_SET)
                        _ = ftruncate(extFD, 0)
                        extModified.withUnsafeBytes { ptr in
                            if let base = ptr.baseAddress { _ = write(extFD, base, ptr.count) }
                        }
                    case "hardLink":
                        if let rmTmp = (try? FileManager.default.contentsOfDirectory(atPath: devDir.path))?
                            .first(where: { $0.hasPrefix(".history.json.") && $0.hasSuffix(".remove.tmp") }) {
                            _ = link(devDir.appendingPathComponent(rmTmp).path, extraLink.path)
                        }
                    default: // canonicalRecreated
                        try? recreatedPayload.write(to: url, options: .atomic)
                        _ = chmod(url.path, 0o600)
                    }
                }

                do {
                    try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                    Issue.record("Expected integrity failure for pre-fchmod \(mutation) during automatic removal")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                }
                store.afterPreChmodCanonicalVerifyHook = nil
                #expect(store.protectionError(for: .history(deviceID: id)) != nil)

                if mutation == "canonicalRecreated" {
                    // Trust MUST NOT advance to `.absent`; subsequent save is rejected, original retains
                    // untouched 0644 permissions in `.conflict.stage.tmp`, and recreated canonical survives sweeps!
                    #expect(throws: MetricsStoreError.self) {
                        try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    }
                    _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
                    let reopened = MetricsStore(baseDirectory: dir)
                    _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

                    #expect(try Data(contentsOf: url) == recreatedPayload)
                    #expect(try reopened.loadHistory(deviceID: id).buckets.first?.seconds == 881)
                    let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                        .filter { $0.hasSuffix(".conflict.stage.tmp") }
                    #expect(conflicts.count == 1)
                    let conflictURL = devDir.appendingPathComponent(conflicts[0])
                    var cSt = stat()
                    #expect(lstat(conflictURL.path, &cSt) == 0)
                    #expect((cSt.st_mode & 0o777) == 0o644)
                    #expect(try Data(contentsOf: conflictURL) == origBytes)
                } else {
                    var st = stat()
                    #expect(lstat(url.path, &st) == 0)
                    #expect((st.st_mode & 0o777) == 0o644)
                    #expect(try Data(contentsOf: url) == (mutation == "inPlaceWrite" ? extModified : origBytes))
                }
            }
        }
    }

    @Test("R22-4: Legacy 4-part (.i<origIno>) and current 5-part (.i<origIno>.s<createdIno>) .replaceWrite reject a distinct private 0600 identical-byte canonical inode substituted before reopening across both save and sweep (A-S3-70, A-S3-81)")
    func fourPartReplaceWriteRejectsPreReopenIdenticalByteCanonicalSubstitution() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)

        for formatKind in ["legacy4Part", "current5Part"] {
            for recoveryPath in ["save", "sweep"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = MetricsStore(baseDirectory: dir)
                let id = "dev-r22-rw-prereopen-\(formatKind)-\(recoveryPath)"
                try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ]))
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                let url = store.historyURL(for: id)
                let devDir = url.deletingLastPathComponent()
                let origB1 = try Data(contentsOf: url)

                // Interrupt identical-byte replacement (`b1 -> b1`) before commit, leaving 5-part `.i<origIno>.s<createdIno>.write.tmp`.
                store.interruptAtStage = .beforeCommit
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                    Issue.record("Expected beforeCommit interruption")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                }
                store.interruptAtStage = nil

                let staged = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".write.tmp") }
                #expect(staged.count == 1)
                let prefix = ".history.json."
                let suffix = ".write.tmp"
                let stagedName = staged[0]
                #expect(stagedName.hasPrefix(prefix) && stagedName.hasSuffix(suffix))
                let middle = String(stagedName.dropFirst(prefix.count).dropLast(suffix.count))
                let parts = middle.split(separator: ".", omittingEmptySubsequences: false)
                #expect(parts.count == 5)
                #expect(parts[3].hasPrefix("i"))
                #expect(parts[4].hasPrefix("s"))

                if formatKind == "legacy4Part" {
                    // Explicitly strip ONLY `.s<createdIno>` to construct the exact legacy 4-part fixture (A-S3-81).
                    let legacy4Middle = parts[0..<4].joined(separator: ".")
                    let legacy4Parts = legacy4Middle.split(separator: ".", omittingEmptySubsequences: false)
                    #expect(legacy4Parts.count == 4)
                    #expect(legacy4Parts[3].hasPrefix("i"))
                    let legacy4Name = prefix + legacy4Middle + suffix
                    #expect(rename(devDir.appendingPathComponent(stagedName).path, devDir.appendingPathComponent(legacy4Name).path) == 0)
                }

                // Substitute canonical history.json BEFORE reopening with a distinct private single-link 0600 inode!
                let extTmp = devDir.appendingPathComponent("ext-prereopen-0600.tmp")
                try origB1.write(to: extTmp)
                #expect(chmod(extTmp.path, 0o600) == 0)
                #expect(rename(extTmp.path, url.path) == 0)

                let reopened = MetricsStore(baseDirectory: dir)
                if recoveryPath == "sweep" {
                    let sweep = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: Calendar(identifier: .gregorian), batteryRetentionDays: 30)
                    #expect(!sweep.errors.isEmpty)
                    #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                } else {
                    _ = try reopened.loadHistory(deviceID: id)
                    do {
                        try reopened.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                        Issue.record("Expected integrity failure when \(formatKind) .replaceWrite encounters distinct private canonical inode")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    #expect(reopened.protectionError(for: .history(deviceID: id)) != nil)
                }

                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origB1)
            }
        }
    }

    @Test("R22-5: Closed temp-file cleanup binds created inode, seals recoverable substitutions out of sweep eligibility with preservation-failure handling, and checks creation-identity capture (A-S3-71)")
    func closedTempCleanupPreservesSubstitutedIdenticalByteInodeAndHandlesCaptureFailure() async throws {
        final class InoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ino_t = 0
            func set(_ v: ino_t) { lock.withLock { value = v } }
            func get() -> ino_t { lock.withLock { value } }
        }
        final class StringBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String = ""
            func set(_ v: String) { lock.withLock { value = v } }
            func get() -> String { lock.withLock { value } }
        }
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ v: Data) { lock.withLock { value = v } }
            func get() -> Data { lock.withLock { value } }
        }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let cal = Calendar(identifier: .gregorian)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        // 1) Failed initial rename (`failNextInitialStageRename`) & failed swap (`failNextCommitSwap`,
        //    tested BOTH with conflict sealing succeeding AND with `failNextConflictRename = true`):
        //    Substitute the staging name with an identical-byte distinct private 0600 inode during `beforeErrorCleanupHook` ->
        //    MUST NOT unlink the substituted inode, MUST durably seal recoverable `.swap.tmp` to `.conflict.stage.tmp`
        //    when sealing succeeds, AND EVEN WHEN conflict sealing fails MUST still preserve substituted inode and bytes
        //    across BOTH same-store AND reopened retention sweeps via `s<createdIno>` filename binding (A-S3-71)!
        for (failureKind, failSeal) in [("initialRename", false), ("commitSwap", false), ("commitSwap", true)] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r22-closedtemp-\(failureKind)-\(failSeal ? "failseal" : "sealed")"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            let subIno = InoBox()
            let stagedNameBox = StringBox()
            let subBytesBox = DataBox()
            if failureKind == "initialRename" {
                store.failNextInitialStageRename = true
            } else {
                store.failNextCommitSwap = true
            }
            if failSeal { store.failNextConflictRename = true }
            store.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == url else { return }
                let stageURL = devDir.appendingPathComponent(name)
                guard let exactBytes = try? Data(contentsOf: stageURL) else { return }
                let replacement = devDir.appendingPathComponent("ext-closedtemp-same-bytes.tmp")
                try? exactBytes.write(to: replacement)
                _ = chmod(replacement.path, 0o600)
                var st = stat()
                if lstat(replacement.path, &st) == 0 { subIno.set(st.st_ino) }
                stagedNameBox.set(name)
                subBytesBox.set(exactBytes)
                _ = rename(replacement.path, stageURL.path)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure on substituted closed temp inode during \(failureKind) (failSeal=\(failSeal))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                if failSeal {
                    #expect(err.localizedDescription.contains("conflict seal failed"))
                }
            }
            store.beforeErrorCleanupHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            // Run BOTH same-store and reopened retention sweeps: substituted inode & bytes MUST survive both!
            _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

            let devEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            if failureKind == "commitSwap" {
                // Whether sealed immediately OR left at `.swap.tmp` after failed conflict seal and sealed on sweep,
                // the substituted inode and exact bytes MUST survive BOTH sweeps!
                #expect(!devEntries.contains(stagedNameBox.get()))
                let conflicts = devEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                let sealedURL = devDir.appendingPathComponent(conflicts[0])
                var survSt = stat()
                #expect(lstat(sealedURL.path, &survSt) == 0)
                #expect(survSt.st_ino == subIno.get())
                #expect(try Data(contentsOf: sealedURL) == subBytesBox.get())
            } else {
                // `.stage.tmp` is already outside automatic cleanup eligibility and survives both sweeps untouched!
                let survivingURL = devDir.appendingPathComponent(stagedNameBox.get())
                var survSt = stat()
                #expect(lstat(survivingURL.path, &survSt) == 0)
                #expect(survSt.st_ino == subIno.get())
                #expect(try Data(contentsOf: survivingURL) == subBytesBox.get())
            }
        }

        // 2) Concurrent salt `EEXIST` cleanup: substitute closed salt staging with an identical-byte distinct 0600 inode ->
        //    durably sealed to `.conflict.stage.tmp`, surviving BOTH same-store AND reopened retention sweeps,
        //    while valid concurrent salt is returned with diagnostic; AND failed preservation (`failNextConflictRename`)
        //    fails closed explicitly without returning the concurrent salt AND still survives BOTH sweeps via `s<createdIno>`!
        for failSeal in [false, true] {
            let addr = failSeal ? "AA:BB:CC:DD:EE:7A" : "AA:BB:CC:DD:EE:70"
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let saltURL = dir.appendingPathComponent("salt.key")
            let concurrentSalt = Data((0..<32).map { UInt8(($0 * 37 + 11) & 0xFF) })

            let subIno = InoBox()
            let stagedNameBox = StringBox()
            let subBytesBox = DataBox()
            if failSeal { store.failNextConflictRename = true }
            store.beforeCommitHook = { action in
                guard case .create(let u) = action, u == saltURL else { return }
                try? concurrentSalt.write(to: saltURL, options: .atomic)
                _ = chmod(saltURL.path, 0o600)
            }
            store.beforeErrorCleanupHook = { targetURL, name in
                guard targetURL == saltURL else { return }
                let stageURL = dir.appendingPathComponent(name)
                guard let exactBytes = try? Data(contentsOf: stageURL) else { return }
                let replacement = dir.appendingPathComponent("ext-salt-closedtemp-same-bytes.tmp")
                try? exactBytes.write(to: replacement)
                _ = chmod(replacement.path, 0o600)
                var st = stat()
                if lstat(replacement.path, &st) == 0 { subIno.set(st.st_ino) }
                stagedNameBox.set(name)
                subBytesBox.set(exactBytes)
                _ = rename(replacement.path, stageURL.path)
            }

            if failSeal {
                do {
                    _ = try store.deviceID(forRawAddress: addr)
                    Issue.record("Expected explicit conflict-seal failure when salt substitution cannot be sealed")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == true)
                    #expect(err.localizedDescription.contains("conflict seal failed"))
                }
                store.beforeCommitHook = nil
                store.beforeErrorCleanupHook = nil
                let immediateURL = dir.appendingPathComponent(stagedNameBox.get())
                var immSt = stat()
                #expect(lstat(immediateURL.path, &immSt) == 0)
                #expect(immSt.st_ino == subIno.get())

                // Run BOTH same-store and reopened retention sweeps even after failed conflict seal!
                // Because `.salt.key.<tx>.<hex>.s<createdIno>.write.tmp` binds `createdIno`, recovery
                // MUST reject the substituted inode, seal it, and preserve its inode and bytes across BOTH sweeps!
                let sweep1 = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
                #expect(!sweep1.errors.isEmpty)
                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

                let rootEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                #expect(!rootEntries.contains(stagedNameBox.get()))
                let conflicts = rootEntries.filter { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                let sealedURL = dir.appendingPathComponent(conflicts[0])
                var survSt = stat()
                #expect(lstat(sealedURL.path, &survSt) == 0)
                #expect(survSt.st_ino == subIno.get())
                #expect(try Data(contentsOf: sealedURL) == subBytesBox.get())
            } else {
                let derived = try store.deviceID(forRawAddress: addr)
                store.beforeCommitHook = nil
                store.beforeErrorCleanupHook = nil
                #expect(derived == DeviceIdentity.deriveDeviceID(rawAddress: addr, salt: concurrentSalt))
                #expect(store.lastError != nil)

                // Run BOTH same-store and reopened retention sweeps: sealed salt substitution MUST survive both!
                _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
                let reopened = MetricsStore(baseDirectory: dir)
                _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

                let rootEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                #expect(!rootEntries.contains(stagedNameBox.get()))
                let conflicts = rootEntries.filter { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                let sealedURL = dir.appendingPathComponent(conflicts[0])
                var survSt = stat()
                #expect(lstat(sealedURL.path, &survSt) == 0)
                #expect(survSt.st_ino == subIno.get())
                #expect(try Data(contentsOf: sealedURL) == subBytesBox.get())
            }
        }

        // 3) Failed creation-identity capture control (`failNextCreatedInodeCapture = true`):
        //    Both JSON write and salt creation fail closed with retryable `.writeFailed`, leave `.stage.tmp`
        //    untouched, and succeed on the next healthy attempt!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let addr = "AA:BB:CC:DD:EE:71"

            store.failNextCreatedInodeCapture = true
            do {
                _ = try store.deviceID(forRawAddress: addr)
                Issue.record("Expected retryable writeFailed on salt creation-identity capture failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("capture created salt staging identity"))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix(".salt.key.") && $0.hasSuffix(".stage.tmp") })
            let saltID = try store.deviceID(forRawAddress: addr)
            #expect(!saltID.isEmpty)

            let id = "dev-r22-capture-fail"
            store.failNextCreatedInodeCapture = true
            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                Issue.record("Expected retryable writeFailed on JSON creation-identity capture failure")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == false)
                #expect(err.localizedDescription.contains("capture created staging file identity"))
            }
            let devDir = store.historyURL(for: id).deletingLastPathComponent()
            #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasPrefix(".history.json.") && $0.hasSuffix(".stage.tmp") })
            #expect(store.protectionError(for: .history(deviceID: id)) == nil)
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets == [b1])
        }
    }

    // MARK: - 28. Round 23 Rollback Swap-Boundary Binding and Automatic Removal Absence Proofs (A-S3-73, A-S3-74)

    @Test("R23-1: Racing rollback swap checks dual identities before reversing and checks reverse-swap return value explicitly (A-S3-73)")
    func racingRollbackSwapEnforcesDualIdentityAndReverseSwapStatus() throws {
        final class InoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ino_t = 0
            func set(_ v: ino_t) { lock.withLock { value = v } }
            func get() -> ino_t { lock.withLock { value } }
        }

        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 300)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 600)
        let ext1 = Data(#"{"buckets":[{"key":{"day":18,"hour":14,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":444}],"schemaVersion":1}"#.utf8)
        let ext2 = Data(#"{"buckets":[{"key":{"day":18,"hour":15,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":666}],"schemaVersion":1}"#.utf8)
        let ext3 = Data(#"{"buckets":[{"key":{"day":18,"hour":16,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":888}],"schemaVersion":1}"#.utf8)

        // 1) Racing canonical writer displaced to tempName, then tempName replaced AGAIN before reverse swap ->
        //    reverse swap MUST NOT run; restored ext1 stays at canonical and ext3 is sealed to `.conflict.stage.tmp`!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r23-racing-temp-changed"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let ext1Ino = InoBox()
            let ext3Ino = InoBox()

            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    let tmp = devDir.appendingPathComponent("ext1-r23.tmp")
                    try? ext1.write(to: tmp)
                    _ = chmod(tmp.path, 0o600)
                    var st = stat()
                    if lstat(tmp.path, &st) == 0 { ext1Ino.set(st.st_ino) }
                    _ = rename(tmp.path, u.path)
                }
            }
            store.beforeRollbackSwapHook = { u in
                guard u == url else { return }
                try? ext2.write(to: u, options: .atomic)
            }
            store.beforePostRollbackReadHook = { tempURL in
                let tmp = devDir.appendingPathComponent("ext3-r23.tmp")
                try? ext3.write(to: tmp)
                _ = chmod(tmp.path, 0o600)
                var st = stat()
                if lstat(tmp.path, &st) == 0 { ext3Ino.set(st.st_ino) }
                _ = rename(tmp.path, tempURL.path)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure when racing temp identity changed before reverse swap")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("identities changed before reversing"))
            }
            store.beforeCommitHook = nil
            store.beforeRollbackSwapHook = nil
            store.beforePostRollbackReadHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == ext1Ino.get())
            #expect(try Data(contentsOf: url) == ext1)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            var cSt = stat()
            #expect(lstat(devDir.appendingPathComponent(conflicts[0]).path, &cSt) == 0)
            #expect(cSt.st_ino == ext3Ino.get())
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == ext3)
        }

        // 2) Failed reverse swap (`failNextReverseRollbackSwap = true`) surfaces explicit error and preserves both payloads!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r23-reverse-swap-fail"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    try? ext1.write(to: u, options: .atomic)
                }
            }
            store.beforeRollbackSwapHook = { u in
                guard u == url else { return }
                try? ext2.write(to: u, options: .atomic)
            }
            store.failNextReverseRollbackSwap = true

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure when reverse rollback swap fails")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("failed to reverse rollback swap"))
            }
            store.beforeCommitHook = nil
            store.beforeRollbackSwapHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)
            #expect(try Data(contentsOf: url) == ext1)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == ext2)
        }

        // 3) In-place canonical edit on the restored original during `beforePostRollbackReadHook` after a racing
        //    canonical replacement (`A-S3-80`): canonical retains exact same inode, so reverse swap MUST detect
        //    content/metadata change, refuse to supersede the newer in-place edit with older `ext2`, keep the
        //    newer canonical contents intact across reopen, and seal older `ext2` as `.conflict.stage.tmp`!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r24-reverse-inplace-canon"
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let ext1Ino = InoBox()
            let extNewerInPlace = Data(#"{"buckets":[{"key":{"day":18,"hour":17,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":991}],"schemaVersion":1}"#.utf8)

            store.beforeCommitHook = { action in
                if case .replace(let u) = action, u == url {
                    let tmp = devDir.appendingPathComponent("ext1-r24-inplace.tmp")
                    try? ext1.write(to: tmp)
                    _ = chmod(tmp.path, 0o600)
                    var st = stat()
                    if lstat(tmp.path, &st) == 0 { ext1Ino.set(st.st_ino) }
                    _ = rename(tmp.path, u.path)
                }
            }
            store.beforeRollbackSwapHook = { u in
                guard u == url else { return }
                try? ext2.write(to: u, options: .atomic)
            }
            store.beforePostRollbackReadHook = { _ in
                // Perform an IN-PLACE edit on canonical `url` (keeping exact `ext1Ino`!).
                let fd = open(url.path, O_RDWR)
                guard fd >= 0 else { return }
                defer { close(fd) }
                _ = lseek(fd, 0, SEEK_SET)
                _ = ftruncate(fd, 0)
                extNewerInPlace.withUnsafeBytes { raw in
                    if let base = raw.baseAddress { _ = write(fd, base, raw.count) }
                }
                _ = fsync(fd)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure when restored canonical is edited in place before reverse swap")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                #expect(err.localizedDescription.contains("identities changed before reversing"))
            }
            store.beforeCommitHook = nil
            store.beforeRollbackSwapHook = nil
            store.beforePostRollbackReadHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            var liveSt = stat()
            #expect(lstat(url.path, &liveSt) == 0)
            #expect(liveSt.st_ino == ext1Ino.get())
            #expect(try Data(contentsOf: url) == extNewerInPlace)
            #expect(try MetricsStore(baseDirectory: dir).loadHistory(deviceID: id).buckets.first?.seconds == 991)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == ext2)
        }
    }

    @Test("R23-2: Automatic removal detects canonical recreation during displaced verification, failed promotion (with staged re-verification), and final cleanup unlink including failed conflict seal (A-S3-74, A-S3-77, A-S3-78, N-S3-R23-02)")
    func automaticRemovalDetectsCanonicalRecreationAfterDisplacedVerifyAndDuringCleanup() async throws {
        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let cal = Calendar(identifier: .gregorian)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let recreatedPayload = Data(#"{"buckets":[{"key":{"day":18,"hour":12,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":999}],"schemaVersion":1}"#.utf8)

        // 1) Canonical recreated during `afterRemovalDisplacedVerifyHook`:
        //    MUST NOT advance trust to `.absent`, MUST NOT `fchmod` the displaced 0644 original, MUST protect the file,
        //    MUST throw integrity error, and MUST preserve BOTH recreated canonical and original across sweeps!
        do {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r23-rm-recreate-normal"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origPayload = try Data(contentsOf: url)
            #expect(chmod(url.path, 0o644) == 0)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            store.afterRemovalDisplacedVerifyHook = { u in
                guard u == url else { return }
                try? recreatedPayload.write(to: u, options: .atomic)
                _ = chmod(u.path, 0o600)
            }

            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure when canonical is recreated during displaced verification")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.afterRemovalDisplacedVerifyHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            #expect(throws: MetricsStoreError.self) {
                try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            }
            _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

            #expect(try Data(contentsOf: url) == recreatedPayload)
            #expect(try reopened.loadHistory(deviceID: id).buckets.first?.seconds == 999)
            let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            let conflictURL = devDir.appendingPathComponent(conflicts[0])
            #expect(try Data(contentsOf: conflictURL) == origPayload)
            var cSt = stat()
            #expect(lstat(conflictURL.path, &cSt) == 0)
            #expect((cSt.st_mode & 0o777) == 0o644)
        }

        // 2) Failed promotion (`failNextOwnedRename = true`, exercising `performOwnedRename` catch block directly
        //    and asserting `failNextOwnedRename == false` consumption, N-S3-R23-02, A-S3-74, A-S3-78):
        //    Test (a) canonical recreated before promotion, (b) canonical recreated DURING failed-promotion
        //    staged verification (`afterFailedPromotionStagedVerifyHook`), AND (c) staged original modified
        //    in place or hard-linked during failed promotion while canonical stays absent -> MUST refuse
        //    retryable warning, reconcile trust, protect file, throw integrity error, and preserve all payloads!
        for promRace in ["canonicalRecreated", "canonicalRecreatedDuringVerify", "stagedInPlaceWrite", "stagedHardLink"] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r25-rm-failprom-\(promRace)"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origPayload = try Data(contentsOf: url)
            let gen = store.currentGeneration(for: .history(deviceID: id))
            let extFD = open(url.path, O_RDWR)
            #expect(extFD >= 0)
            defer { if extFD >= 0 { close(extFD) } }
            let stagedEdited = Data(#"{"buckets":[{"key":{"day":18,"hour":15,"month":12,"utcOffsetSeconds":0,"year":2026},"seconds":775}],"schemaVersion":1}"#.utf8)
            let extraLink = dir.appendingPathComponent("failprom-hardlink-\(promRace).json")

            store.failNextOwnedRename = true
            if promRace == "canonicalRecreatedDuringVerify" {
                store.afterFailedPromotionStagedVerifyHook = { u in
                    guard u == url else { return }
                    try? recreatedPayload.write(to: u, options: .atomic)
                    _ = chmod(u.path, 0o600)
                }
            } else {
                store.beforeRemovalOwnedRenameHook = { u in
                    guard u == url else { return }
                    switch promRace {
                    case "canonicalRecreated":
                        try? recreatedPayload.write(to: u, options: .atomic)
                        _ = chmod(u.path, 0o600)
                    case "stagedInPlaceWrite":
                        _ = lseek(extFD, 0, SEEK_SET)
                        _ = ftruncate(extFD, 0)
                        stagedEdited.withUnsafeBytes { raw in
                            if let base = raw.baseAddress { _ = write(extFD, base, raw.count) }
                        }
                        _ = fsync(extFD)
                    default:
                        if let rmTmp = (try? FileManager.default.contentsOfDirectory(atPath: devDir.path))?
                            .first(where: { $0.hasPrefix(".history.json.") && $0.hasSuffix(".remove.tmp") }) {
                            _ = link(devDir.appendingPathComponent(rmTmp).path, extraLink.path)
                        }
                    }
                }
            }

            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure in failed-promotion catch block (\(promRace))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
            }
            store.beforeRemovalOwnedRenameHook = nil
            store.afterFailedPromotionStagedVerifyHook = nil
            #expect(store.failNextOwnedRename == false)
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            if promRace == "canonicalRecreated" || promRace == "canonicalRecreatedDuringVerify" {
                #expect(throws: MetricsStoreError.self) {
                    try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                }
            }
            _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

            if promRace == "canonicalRecreated" || promRace == "canonicalRecreatedDuringVerify" {
                #expect(try Data(contentsOf: url) == recreatedPayload)
                let conflicts = try FileManager.default.contentsOfDirectory(atPath: devDir.path).filter { $0.hasSuffix(".conflict.stage.tmp") }
                #expect(conflicts.count == 1)
                #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origPayload)
            } else {
                // Canonical stayed absent, so `restoreOrMarkConflict()` restored the modified/hard-linked original back to `url`!
                #expect(try Data(contentsOf: url) == (promRace == "stagedInPlaceWrite" ? stagedEdited : origPayload))
            }
        }

        // 3) Canonical recreated right before final `verifyAndUnlinkHeldFD` (`beforeFinalCleanupUnlinkHook`),
        //    tested BOTH normally AND with `failNextConflictRename = true` (A-S3-74, A-S3-77):
        //    Even when conflict sealing fails, promoted `.remove.owned.tmp` RETAINS canonical-absence and
        //    original-inode requirements so BOTH payloads survive same-store AND reopened retention sweeps!
        for failSeal in [false, true] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r23-rm-recreate-cleanup-\(failSeal ? "failseal" : "sealed")"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()
            let origPayload = try Data(contentsOf: url)
            let gen = store.currentGeneration(for: .history(deviceID: id))

            if failSeal { store.failNextConflictRename = true }
            store.beforeFinalCleanupUnlinkHook = { targetURL, _ in
                guard targetURL == url else { return }
                try? recreatedPayload.write(to: url, options: .atomic)
                _ = chmod(url.path, 0o600)
            }

            do {
                try store.persistHistorySync(HistoryStoreFile(buckets: []), deviceID: id, generation: gen, removeIfEmpty: true)
                Issue.record("Expected integrity failure when canonical is recreated before final removal unlink (failSeal=\(failSeal))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                if failSeal {
                    #expect(err.localizedDescription.contains("conflict seal failed"))
                }
            }
            store.beforeFinalCleanupUnlinkHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            if failSeal {
                let midEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
                #expect(midEntries.contains { $0.hasSuffix(".remove.owned.tmp") })
            }

            // BOTH same-store AND reopened retention sweeps MUST preserve BOTH recreated canonical AND staged original!
            let sweep1 = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
            if failSeal { #expect(!sweep1.errors.isEmpty) }
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

            #expect(try Data(contentsOf: url) == recreatedPayload)
            let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postEntries.contains { $0.hasSuffix(".remove.owned.tmp") || $0.hasSuffix(".remove.tmp") })
            let conflicts = postEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            #expect(try Data(contentsOf: devDir.appendingPathComponent(conflicts[0])) == origPayload)
        }
    }

    // MARK: - 29. Round 24 Swap-Resolution Substitution Sealing Proof (N-S3-R23-01, A-S3-71)

    @Test("R24-1: Identical-byte staging substitution during resolveOwnedSwapsForLiveCanonical seals durably and survives same-store and reopened sweeps even if initial seal fails (N-S3-R23-01, A-S3-71)")
    func swapResolutionStagingSubstitutionSurvivesSweeps() async throws {
        final class InoBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ino_t = 0
            func set(_ v: ino_t) { lock.withLock { value = v } }
            func get() -> ino_t { lock.withLock { value } }
        }
        final class StringBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String = ""
            func set(_ v: String) { lock.withLock { value = v } }
            func get() -> String { lock.withLock { value } }
        }
        final class DataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Data()
            func set(_ v: Data) { lock.withLock { value = v } }
            func get() -> Data { lock.withLock { value } }
        }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let cal = Calendar(identifier: .gregorian)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)

        for (stageKind, failSeal) in [("replaceWrite", false), ("replaceWrite", true), ("rollbackTmp", false), ("rollbackTmp", true)] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MetricsStore(baseDirectory: dir)
            let id = "dev-r24-swapres-\(stageKind)-\(failSeal ? "failseal" : "sealed")"
            try store.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                MetricsDeviceRecord(id: id, alias: "XM6", historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false, createdAt: now, lastSeenAt: now)
            ]))
            try store.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
            let url = store.historyURL(for: id)
            let devDir = url.deletingLastPathComponent()

            if stageKind == "replaceWrite" {
                store.interruptAtStage = .beforeCommit
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    Issue.record("Expected beforeCommit interruption")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                }
                store.interruptAtStage = nil
            } else {
                // Leave `.rollback.tmp` via `failNextDisplacedChmod` + `failNextDirFsync` on 0644 original.
                #expect(chmod(url.path, 0o644) == 0)
                store.failNextDisplacedChmod = true
                store.failNextDirFsync = true
                do {
                    try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                    Issue.record("Expected retryable displaced chmod error leaving .rollback.tmp")
                } catch let err as MetricsStoreError {
                    #expect(err.isIntegrityFailure == false)
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: devDir.path).contains { $0.hasSuffix(".rollback.tmp") })
            }

            let subIno = InoBox()
            let stagedNameBox = StringBox()
            let subBytesBox = DataBox()
            if failSeal { store.failNextConflictRename = true }
            store.beforeSwapResolutionCheckHook = { targetURL, name in
                guard targetURL == url else { return }
                let stageURL = devDir.appendingPathComponent(name)
                guard let exactBytes = try? Data(contentsOf: stageURL) else { return }
                let repl = devDir.appendingPathComponent("ext-swapres-same-bytes.tmp")
                try? exactBytes.write(to: repl)
                _ = chmod(repl.path, 0o600)
                var st = stat()
                if lstat(repl.path, &st) == 0 { subIno.set(st.st_ino) }
                stagedNameBox.set(name)
                subBytesBox.set(exactBytes)
                _ = rename(repl.path, stageURL.path)
            }

            do {
                try store.saveHistory(HistoryStoreFile(buckets: [b2]), deviceID: id)
                Issue.record("Expected integrity failure on substituted staging in resolveOwnedSwapsForLiveCanonical (\(stageKind)/\(failSeal))")
            } catch let err as MetricsStoreError {
                #expect(err.isIntegrityFailure == true)
                if failSeal {
                    #expect(err.localizedDescription.contains("conflict seal failed"))
                }
            }
            store.beforeSwapResolutionCheckHook = nil
            #expect(store.protectionError(for: .history(deviceID: id)) != nil)

            // Run BOTH same-store and reopened retention sweeps: substituted inode & bytes MUST survive both!
            _ = await store.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
            let reopened = MetricsStore(baseDirectory: dir)
            _ = await reopened.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)

            let postEntries = try FileManager.default.contentsOfDirectory(atPath: devDir.path)
            #expect(!postEntries.contains(stagedNameBox.get()))
            let conflicts = postEntries.filter { $0.hasSuffix(".conflict.stage.tmp") }
            #expect(conflicts.count == 1)
            let sealedURL = devDir.appendingPathComponent(conflicts[0])
            var survSt = stat()
            #expect(lstat(sealedURL.path, &survSt) == 0)
            #expect(survSt.st_ino == subIno.get())
            #expect(try Data(contentsOf: sealedURL) == subBytesBox.get())
        }
    }

    // MARK: - 30. Round 26 Post-Decode Canonical Verification for Initial Loads and Unchanged Retention Sweeps (A-S3-83)

    @Test("R26-1: Initial JSON loads and unchanged retention sweeps detect mid-decode canonical replacement and directory substitution while preserving legacy 0644 reads (A-S3-83, A-S3-86, A-S3-87)")
    func initialLoadsAndUnchangedSweepsDetectMidDecodeReplacementAndDirectorySubstitution() async throws {
        final class BoolBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set(_ v: Bool) { lock.withLock { value = v } }
            func get() -> Bool { lock.withLock { value } }
        }

        let now = Date(timeIntervalSince1970: 1_797_595_200)
        let cal = Calendar(identifier: .gregorian)
        let b1 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 9, utcOffsetSeconds: 0), seconds: 600)
        let b2 = HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: 10, utcOffsetSeconds: 0), seconds: 900)
        let bat1 = BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 82, charging: false, recordedAt: now))
        let bat2 = BatteryStoreFile(segments: [], lastReading: BatteryReadingRecord(percent: 41, charging: false, recordedAt: now))

        // 1) Initial loads (`index.json`, `history.json`, `battery.json`) on legacy 0644 files:
        //    - Control: untouched legacy 0644 files still load cleanly.
        //    - Mid-decode canonical replacement (`afterReadDecodeHook`) throws integrity error, protects file,
        //      and does not return obsolete data or register stale trust.
        //    - Mid-decode directory substitution throws integrity error, protects file, proves distinct
        //      directory identity after move, and preserves new dir.
        for fileKind in ["index", "history", "battery"] {
            for race in ["legacy0644Control", "midDecodeFileReplace", "midDecodeDirReplace"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let seed = MetricsStore(baseDirectory: dir)
                let id = "dev-r26-load-\(fileKind)-\(race)"
                let idx1 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6-Old", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ])
                let idx2 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6-New", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ])
                try seed.saveIndex(idx1)
                try seed.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try seed.saveBattery(bat1, deviceID: id)

                let targetURL: URL
                let kind: MetricsDataKind
                let replacementBytes: Data
                switch fileKind {
                case "index":
                    targetURL = dir.appendingPathComponent("index.json")
                    kind = .index
                    replacementBytes = try BloodMetricsBridge.encodeIndexJSON(idx2, label: "index.json")
                case "history":
                    targetURL = seed.historyURL(for: id)
                    kind = .history(deviceID: id)
                    replacementBytes = try BloodMetricsBridge.encodeHistoryJSON(HistoryStoreFile(buckets: [b2]), label: "history.json")
                default:
                    targetURL = seed.batteryURL(for: id)
                    kind = .battery(deviceID: id)
                    replacementBytes = try BloodMetricsBridge.encodeBatteryJSON(bat2, label: "battery.json")
                }
                #expect(chmod(targetURL.path, 0o644) == 0)
                let origBytes = try Data(contentsOf: targetURL)
                let parentDir = targetURL.deletingLastPathComponent()
                var origParentSt = stat()
                #expect(lstat(parentDir.path, &origParentSt) == 0)

                let reader = MetricsStore(baseDirectory: dir)
                let movedDir = dir.deletingLastPathComponent().appendingPathComponent("moved-r26-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: movedDir) }
                let mutationSucceeded = BoolBox()

                if race == "midDecodeFileReplace" {
                    reader.afterReadDecodeHook = { u in
                        guard u == targetURL else { return }
                        do {
                            try replacementBytes.write(to: targetURL, options: .atomic)
                            if chmod(targetURL.path, 0o600) == 0 {
                                mutationSucceeded.set(true)
                            }
                        } catch {}
                    }
                } else if race == "midDecodeDirReplace" {
                    reader.afterReadDecodeHook = { u in
                        guard u == targetURL else { return }
                        do {
                            try FileManager.default.moveItem(at: parentDir, to: movedDir)
                            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                            guard chmod(parentDir.path, 0o700) == 0 else { return }
                            try replacementBytes.write(to: targetURL, options: .atomic)
                            guard chmod(targetURL.path, 0o600) == 0 else { return }
                            mutationSucceeded.set(true)
                        } catch {}
                    }
                }

                if race == "legacy0644Control" {
                    switch fileKind {
                    case "index":
                        #expect(try reader.loadIndex().devices.first?.alias == "XM6-Old")
                    case "history":
                        #expect(try reader.loadHistory(deviceID: id).buckets == [b1])
                    default:
                        #expect(try reader.loadBattery(deviceID: id).lastReading?.percent == 82)
                    }
                    #expect(reader.protectionError(for: kind) == nil)
                    #expect(try Data(contentsOf: targetURL) == origBytes)
                } else {
                    do {
                        switch fileKind {
                        case "index":
                            _ = try reader.loadIndex()
                        case "history":
                            _ = try reader.loadHistory(deviceID: id)
                        default:
                            _ = try reader.loadBattery(deviceID: id)
                        }
                        Issue.record("Expected integrity failure for \(fileKind) / \(race)")
                    } catch let err as MetricsStoreError {
                        #expect(err.isIntegrityFailure == true)
                    }
                    reader.afterReadDecodeHook = nil
                    #expect(mutationSucceeded.get() == true)
                    if race == "midDecodeDirReplace" {
                        var movedSt = stat()
                        var newParentSt = stat()
                        #expect(lstat(movedDir.path, &movedSt) == 0)
                        #expect(movedSt.st_dev == origParentSt.st_dev && movedSt.st_ino == origParentSt.st_ino)
                        #expect(lstat(parentDir.path, &newParentSt) == 0)
                        #expect(newParentSt.st_ino != origParentSt.st_ino)
                    }
                    #expect(reader.protectionError(for: kind) != nil)
                    // Fresh store sees the external replacement intact!
                    let fresh = MetricsStore(baseDirectory: dir)
                    switch fileKind {
                    case "index":
                        #expect(try fresh.loadIndex().devices.first?.alias == "XM6-New")
                    case "history":
                        #expect(try fresh.loadHistory(deviceID: id).buckets == [b2])
                    default:
                        #expect(try fresh.loadBattery(deviceID: id).lastReading?.percent == 41)
                    }
                }
            }
        }

        // 2) Unchanged retention sweeps (`pruneFilesOnDisk` where NO pruning is needed):
        //    - Control: untouched legacy 0644 files pass unchanged with zero errors, zero protection,
        //      and unchanged bytes and mode.
        //    - Mid-decode canonical replacement AND mid-decode directory substitution on `index.json`,
        //      `history.json`, and `battery.json` MUST be detected, surface sweep errors, protect the file,
        //      prove distinct directory identity after move, and preserve external replacements intact!
        for fileKind in ["index", "history", "battery"] {
            for race in ["legacy0644Control", "midDecodeFileReplace", "midDecodeDirReplace"] {
                let dir = try makeTempMetricsDirectory()
                defer { try? FileManager.default.removeItem(at: dir) }
                let seed = MetricsStore(baseDirectory: dir)
                let id = "dev-r26-sweep-\(fileKind)-\(race)"
                let idx1 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6-Old", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ])
                let idx2 = MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 3, devices: [
                    MetricsDeviceRecord(id: id, alias: "XM6-New", historyEnabled: true, historyPaused: false, batteryEnabled: true, batteryPaused: false, createdAt: now, lastSeenAt: now)
                ])
                try seed.saveIndex(idx1)
                try seed.saveHistory(HistoryStoreFile(buckets: [b1]), deviceID: id)
                try seed.saveBattery(bat1, deviceID: id)

                let targetURL: URL
                let kind: MetricsDataKind
                let replacementBytes: Data
                switch fileKind {
                case "index":
                    targetURL = dir.appendingPathComponent("index.json")
                    kind = .index
                    replacementBytes = try BloodMetricsBridge.encodeIndexJSON(idx2, label: "index.json")
                case "history":
                    targetURL = seed.historyURL(for: id)
                    kind = .history(deviceID: id)
                    replacementBytes = try BloodMetricsBridge.encodeHistoryJSON(HistoryStoreFile(buckets: [b2]), label: "history.json")
                default:
                    targetURL = seed.batteryURL(for: id)
                    kind = .battery(deviceID: id)
                    replacementBytes = try BloodMetricsBridge.encodeBatteryJSON(bat2, label: "battery.json")
                }
                #expect(chmod(targetURL.path, 0o644) == 0)
                let origBytes = try Data(contentsOf: targetURL)
                let parentDir = targetURL.deletingLastPathComponent()
                var origParentSt = stat()
                #expect(lstat(parentDir.path, &origParentSt) == 0)

                let sweeper = MetricsStore(baseDirectory: dir)
                let movedDir = dir.deletingLastPathComponent().appendingPathComponent("moved-r26-sweep-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: movedDir) }
                let mutationSucceeded = BoolBox()

                if race == "midDecodeFileReplace" {
                    sweeper.afterReadDecodeHook = { u in
                        guard u == targetURL else { return }
                        do {
                            try replacementBytes.write(to: targetURL, options: .atomic)
                            if chmod(targetURL.path, 0o600) == 0 {
                                mutationSucceeded.set(true)
                            }
                        } catch {}
                    }
                } else if race == "midDecodeDirReplace" {
                    sweeper.afterReadDecodeHook = { u in
                        guard u == targetURL else { return }
                        do {
                            try FileManager.default.moveItem(at: parentDir, to: movedDir)
                            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                            guard chmod(parentDir.path, 0o700) == 0 else { return }
                            try replacementBytes.write(to: targetURL, options: .atomic)
                            guard chmod(targetURL.path, 0o600) == 0 else { return }
                            mutationSucceeded.set(true)
                        } catch {}
                    }
                }

                let sweep = await sweeper.pruneFilesOnDisk(relativeTo: now, calendar: cal, batteryRetentionDays: 30)
                sweeper.afterReadDecodeHook = nil

                if race == "legacy0644Control" {
                    #expect(sweep.errors.isEmpty)
                    #expect(sweeper.protectionError(for: kind) == nil)
                    #expect(try Data(contentsOf: targetURL) == origBytes)
                    var postSt = stat()
                    #expect(lstat(targetURL.path, &postSt) == 0)
                    #expect((postSt.st_mode & 0o777) == 0o644)
                } else {
                    #expect(mutationSucceeded.get() == true)
                    if race == "midDecodeDirReplace" {
                        var movedSt = stat()
                        var newParentSt = stat()
                        #expect(lstat(movedDir.path, &movedSt) == 0)
                        #expect(movedSt.st_dev == origParentSt.st_dev && movedSt.st_ino == origParentSt.st_ino)
                        #expect(lstat(parentDir.path, &newParentSt) == 0)
                        #expect(newParentSt.st_ino != origParentSt.st_ino)
                    }
                    #expect(!sweep.errors.isEmpty)
                    #expect(sweeper.protectionError(for: kind) != nil)

                    let fresh = MetricsStore(baseDirectory: dir)
                    switch fileKind {
                    case "index":
                        #expect(try fresh.loadIndex().devices.first?.alias == "XM6-New")
                    case "history":
                        #expect(try fresh.loadHistory(deviceID: id).buckets == [b2])
                    default:
                        #expect(try fresh.loadBattery(deviceID: id).lastReading?.percent == 41)
                    }
                }
            }
        }
    }
}
