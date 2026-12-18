import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Store Errors

enum MetricsStoreError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(file: String, found: Int, supported: Int)
    case unreadableFile(file: String, reason: String)
    case writeFailed(file: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let file, let found, let supported):
            return "\(file) uses schema version \(found) (supported: \(supported)). Existing data was preserved."
        case .unreadableFile(let file, let reason):
            return "Couldn't read \(file) (\(reason)). Existing data was preserved."
        case .writeFailed(let file, let reason):
            return "Couldn't save \(file) (\(reason))."
        }
    }
}

enum MetricsDataKind: Hashable, Sendable {
    case index
    case history(deviceID: String)
    case battery(deviceID: String)

    var deviceID: String? {
        switch self {
        case .index: return nil
        case .history(let id), .battery(let id): return id
        }
    }
}

struct RetentionDiskSweepResult: Sendable {
    var errors: [String] = []
}

// MARK: - Local Versioned Atomic Store

/// Manages private-to-user versioned JSON files under Application Support/Muffle/Metrics.
///
/// Safety guarantees:
/// - Directories are created with `0o700` permissions; files are written atomically with `0o600`.
/// - Raw Bluetooth addresses are never stored; a local `0o600` salt hashes addresses via HMAC-SHA256.
/// - Corrupt or newer-schema files are never overwritten or reset; errors are surfaced to the caller.
/// - Pending saves and background retention sweeps are tracked by generation and serialized on a dedicated
///   utility I/O queue so stale writes can never resurrect cleared or expired data and heavy I/O stays off MainActor.
@MainActor
final class MetricsStore {
    let baseDirectory: URL
    private let io: StoreIO

    private struct PendingSave {
        let task: Task<Void, Never>
        let generation: UInt64
        let flushNow: @MainActor (UInt64) -> Void
    }
    private var pendingSaveTasks: [MetricsDataKind: PendingSave] = [:]
    private var cachedSalt: Data?

    /// Non-nil when a file could not be read or written; files on disk are preserved intact.
    private(set) var lastError: String?

    init(baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        let resolvedDirectory: URL
        if let baseDirectory {
            resolvedDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            resolvedDirectory = appSupport
                .appendingPathComponent("Muffle", isDirectory: true)
                .appendingPathComponent("Metrics", isDirectory: true)
        }
        self.baseDirectory = resolvedDirectory
        self.io = StoreIO(baseDirectory: resolvedDirectory, fileManager: fileManager)
    }

    // MARK: - Paths

    private var saltURL: URL { io.saltURL }
    private var indexURL: URL { io.indexURL }

    func historyURL(for deviceID: String) -> URL {
        io.historyURL(for: deviceID)
    }

    func batteryURL(for deviceID: String) -> URL {
        io.batteryURL(for: deviceID)
    }

    func protectionError(for kind: MetricsDataKind) -> String? {
        let url: URL
        switch kind {
        case .history(let id): url = historyURL(for: id)
        case .battery(let id): url = batteryURL(for: id)
        case .index: url = indexURL
        }
        return io.protectionError(for: url)?.localizedDescription
    }

    var remainingProtectionError: String? { io.protectionError(for: nil)?.localizedDescription }

    func clearError() {
        lastError = nil
    }

    // MARK: - Salt & Device ID

    func deviceID(forRawAddress rawAddress: String) throws -> String {
        let salt = try loadOrCreateSalt()
        return DeviceIdentity.deriveDeviceID(rawAddress: rawAddress, salt: salt)
    }

    private func loadOrCreateSalt() throws -> Data {
        if let cachedSalt { return cachedSalt }
        do {
            let data = try io.loadOrCreateSaltSync()
            cachedSalt = data
            return data
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Index

    func loadIndex() throws -> MetricsIndexFile {
        do {
            return try io.loadIndexSync()
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func saveIndex(_ index: MetricsIndexFile) throws {
        do {
            try io.saveIndexSync(index)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - History

    func loadHistory(deviceID: String) throws -> HistoryStoreFile {
        do {
            return try io.loadHistorySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func saveHistory(_ history: HistoryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        do {
            try io.saveHistorySync(history, deviceID: deviceID, expectedGeneration: generation)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func persistHistoryAsync(_ history: HistoryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) async -> MetricsStoreError? {
        let error = await io.persistHistoryAsync(history, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        if let error {
            lastError = error.localizedDescription
        }
        return error
    }

    func persistHistorySync(_ history: HistoryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) throws {
        do {
            try io.persistHistorySync(history, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func clearHistory(deviceID: String) throws {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        cancelPendingSave(for: kind)
        bumpGeneration(for: kind)
        do {
            try io.removeHistorySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Battery

    func loadBattery(deviceID: String) throws -> BatteryStoreFile {
        do {
            return try io.loadBatterySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func saveBattery(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        do {
            try io.saveBatterySync(battery, deviceID: deviceID, expectedGeneration: generation)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func persistBatteryAsync(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) async -> MetricsStoreError? {
        let error = await io.persistBatteryAsync(battery, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        if let error {
            lastError = error.localizedDescription
        }
        return error
    }

    func persistBatterySync(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) throws {
        do {
            try io.persistBatterySync(battery, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    func clearBattery(deviceID: String) throws {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        cancelPendingSave(for: kind)
        bumpGeneration(for: kind)
        do {
            try io.removeBatterySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Background Retention Enforcement

    func pruneFilesOnDisk(
        relativeTo now: Date,
        calendar: Calendar,
        batteryRetentionDays: Int
    ) async -> RetentionDiskSweepResult {
        let result = await io.pruneFilesOnDisk(
            relativeTo: now,
            calendar: calendar,
            batteryRetentionDays: batteryRetentionDays
        )
        if let firstError = result.errors.first {
            lastError = firstError
        }
        return result
    }

    /// Waits for any currently-executing background I/O block to finish (used on clean shutdown).
    func drainIO() {
        io.drainSync()
    }

    // MARK: - Deferred Save Scheduling & Cancellation

    func currentGeneration(for kind: MetricsDataKind) -> UInt64 {
        io.currentGeneration(for: kind)
    }

    @discardableResult
    func bumpGeneration(for kind: MetricsDataKind) -> UInt64 {
        io.bumpGeneration(for: kind)
    }

    /// Schedules a coalesced debounced save that runs off the main thread and automatically aborts
    /// if cancelled or superseded by a clear, retention prune, or newer save.
    func scheduleSave(
        kind: MetricsDataKind,
        delay: Duration = .milliseconds(250),
        asyncWrite: @escaping @MainActor (UInt64) async -> Void,
        syncFlush: @escaping @MainActor (UInt64) -> Void
    ) {
        pendingSaveTasks[kind]?.task.cancel()
        let generation = bumpGeneration(for: kind)
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self, !Task.isCancelled else { return }
            guard self.currentGeneration(for: kind) == generation else { return }
            // Shutdown must still be able to flush a write waiting to enter the I/O queue.
            await asyncWrite(generation)
            if self.pendingSaveTasks[kind]?.generation == generation {
                self.pendingSaveTasks[kind] = nil
            }
        }
        pendingSaveTasks[kind] = PendingSave(task: task, generation: generation, flushNow: syncFlush)
    }

    func flushPendingSaves() {
        for kind in Array(pendingSaveTasks.keys) {
            flushPendingSave(for: kind)
        }
    }

    func flushPendingSaves(forDeviceID deviceID: String) {
        flushPendingSave(for: .history(deviceID: deviceID))
        flushPendingSave(for: .battery(deviceID: deviceID))
    }

    func flushPendingSave(for kind: MetricsDataKind) {
        guard let save = pendingSaveTasks.removeValue(forKey: kind) else { return }
        save.task.cancel()
        if currentGeneration(for: kind) == save.generation {
            save.flushNow(bumpGeneration(for: kind))
        }
    }

    func cancelPendingSave(for kind: MetricsDataKind) {
        pendingSaveTasks[kind]?.task.cancel()
        pendingSaveTasks[kind] = nil
    }

    var pendingSaveCount: Int { pendingSaveTasks.count }

    // MARK: - Retention Pruning

    nonisolated static func pruneHistoryBuckets(_ buckets: [HourBucket], relativeTo now: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> [HourBucket] {
        guard let cutoff = calendar.date(byAdding: .month, value: -12, to: now) else {
            return buckets
        }
        return buckets.filter { bucket in
            guard let start = bucket.key.utcStartDate else { return false }
            // Keep any bucket whose hour end is at or after the 12-month cutoff.
            return start.addingTimeInterval(HourBucket.maxSecondsPerHour) >= cutoff && bucket.seconds > 0
        }
    }

    nonisolated static func pruneHistoryFile(
        _ file: HistoryStoreFile,
        relativeTo now: Date,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> (file: HistoryStoreFile, didChange: Bool) {
        let pruned = pruneHistoryBuckets(file.buckets, relativeTo: now, calendar: calendar)
        let didChange = pruned != file.buckets
        return (
            HistoryStoreFile(schemaVersion: HistoryStoreFile.currentSchemaVersion, buckets: pruned),
            didChange
        )
    }

    nonisolated static func pruneBatterySegments(_ segments: [DischargeSegment], retentionDays: Int = 30, relativeTo now: Date) -> [DischargeSegment] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400.0)
        return segments.filter { segment in
            segment.recordedAt >= cutoff && segment.durationSeconds.isFinite && segment.durationSeconds > 0
                && (0...100).contains(segment.dropPercent)
        }
    }

    nonisolated static func pruneBatteryReading(_ reading: BatteryReadingRecord?, retentionDays: Int = 30, relativeTo now: Date) -> BatteryReadingRecord? {
        guard let reading else { return nil }
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400.0)
        guard reading.recordedAt >= cutoff else { return nil }
        return reading
    }

    nonisolated static func pruneBatteryFile(
        _ file: BatteryStoreFile,
        retentionDays: Int = 30,
        relativeTo now: Date
    ) -> (file: BatteryStoreFile, didChange: Bool) {
        let prunedSegments = pruneBatterySegments(file.segments, retentionDays: retentionDays, relativeTo: now)
        let prunedReading = pruneBatteryReading(file.lastReading, retentionDays: retentionDays, relativeTo: now)
        let didChange = prunedSegments != file.segments || prunedReading != file.lastReading
        return (
            BatteryStoreFile(
                schemaVersion: BatteryStoreFile.currentSchemaVersion,
                segments: prunedSegments,
                lastReading: prunedReading
            ),
            didChange
        )
    }
}

// MARK: - Serialized Background Store I/O

/// Thread-safe I/O worker that serializes all disk reads, atomic writes, removals, and retention sweeps
/// on a dedicated utility DispatchQueue while tracking lock-protected per-resource generations.
private final class StoreIO: @unchecked Sendable {
    let baseDirectory: URL
    private let fileManager: FileManager
    private let queue = DispatchQueue(label: "dev.sarzgit.muffle.metrics-store-io", qos: .utility)
    private let generationLock = NSLock()
    private var generations: [MetricsDataKind: UInt64] = [:]
    // Accessed only on queue. A sweep can discover a replaced file after its data
    // has already been loaded. Even pending writes must respect that discovery.
    private var protectedFiles: [URL: MetricsStoreError] = [:]

    private var trustedDigests: [URL: SHA256.Digest] = [:]

    func protectionError(for url: URL?) -> MetricsStoreError? {
        queue.sync {
            if let url { return protectedFiles[url] }
            return protectedFiles.values.first
        }
    }

    init(baseDirectory: URL, fileManager: FileManager) {
        self.baseDirectory = baseDirectory
        self.fileManager = fileManager
    }

    var saltURL: URL { baseDirectory.appendingPathComponent("salt.key") }
    var indexURL: URL { baseDirectory.appendingPathComponent("index.json") }
    var devicesRootURL: URL { baseDirectory.appendingPathComponent("devices", isDirectory: true) }

    func deviceDirectory(for deviceID: String) -> URL {
        devicesRootURL.appendingPathComponent(deviceID, isDirectory: true)
    }

    func historyURL(for deviceID: String) -> URL {
        deviceDirectory(for: deviceID).appendingPathComponent("history.json")
    }

    func batteryURL(for deviceID: String) -> URL {
        deviceDirectory(for: deviceID).appendingPathComponent("battery.json")
    }

    func currentGeneration(for kind: MetricsDataKind) -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generations[kind] ?? 0
    }

    @discardableResult
    func bumpGeneration(for kind: MetricsDataKind) -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        let next = (generations[kind] ?? 0) &+ 1
        generations[kind] = next
        return next
    }

    func drainSync() {
        queue.sync {}
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Sync Operations

    func loadOrCreateSaltSync() throws -> Data {
        try queue.sync {
            try ensurePrivateDirectory(baseDirectory)
            if fileManager.fileExists(atPath: saltURL.path) {
                do {
                    let data = try Data(contentsOf: saltURL)
                    if data.count >= 32 {
                        return data
                    }
                    throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "key truncated")
                } catch let error as MetricsStoreError {
                    throw error
                } catch {
                    throw MetricsStoreError.unreadableFile(file: "salt.key", reason: error.localizedDescription)
                }
            }

            var bytes = [UInt8](repeating: 0, count: 32)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let data: Data
            if status == errSecSuccess {
                data = Data(bytes)
            } else {
                var rng = SystemRandomNumberGenerator()
                data = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
            }
            try atomicPrivateWrite(data, to: saltURL, label: "salt.key")
            return data
        }
    }

    func loadIndexSync() throws -> MetricsIndexFile {
        try queue.sync {
            guard fileManager.fileExists(atPath: indexURL.path) else {
                return MetricsIndexFile()
            }
            return try readVersionedJSON(
                from: indexURL,
                label: "index.json",
                supportedVersion: MetricsIndexFile.currentSchemaVersion,
                versionKeyPath: \.schemaVersion
            )
        }
    }

    func saveIndexSync(_ index: MetricsIndexFile) throws {
        try queue.sync {
            if let error = protectedFiles[indexURL] { throw error }
            try ensurePrivateDirectory(baseDirectory)
            try writeJSON(index, to: indexURL, label: "index.json")
        }
    }

    func loadHistorySync(deviceID: String) throws -> HistoryStoreFile {
        try queue.sync {
            let url = historyURL(for: deviceID)
            guard fileManager.fileExists(atPath: url.path) else {
                return HistoryStoreFile()
            }
            return try readVersionedJSON(
                from: url,
                label: "history.json",
                supportedVersion: HistoryStoreFile.currentSchemaVersion,
                versionKeyPath: \.schemaVersion
            )
        }
    }

    func saveHistorySync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64?) throws {
        try queue.sync {
            try writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: false)
        }
    }

    func persistHistorySync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) throws {
        try queue.sync {
            try writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty)
        }
    }

    func persistHistoryAsync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) async -> MetricsStoreError? {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    try self.writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty)
                    continuation.resume(returning: nil)
                } catch let error as MetricsStoreError {
                    continuation.resume(returning: error)
                } catch {
                    continuation.resume(returning: MetricsStoreError.writeFailed(file: "history.json", reason: error.localizedDescription))
                }
            }
        }
    }

    func removeHistorySync(deviceID: String) throws {
        try queue.sync {
            try removeFileIfPresent(historyURL(for: deviceID), label: "history.json")
            protectedFiles[historyURL(for: deviceID)] = nil
        }
    }

    func loadBatterySync(deviceID: String) throws -> BatteryStoreFile {
        try queue.sync {
            let url = batteryURL(for: deviceID)
            guard fileManager.fileExists(atPath: url.path) else {
                return BatteryStoreFile()
            }
            return try readVersionedJSON(
                from: url,
                label: "battery.json",
                supportedVersion: BatteryStoreFile.currentSchemaVersion,
                versionKeyPath: \.schemaVersion
            )
        }
    }

    func saveBatterySync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64?) throws {
        try queue.sync {
            try writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: false)
        }
    }

    func persistBatterySync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) throws {
        try queue.sync {
            try writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty)
        }
    }

    func persistBatteryAsync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) async -> MetricsStoreError? {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    try self.writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty)
                    continuation.resume(returning: nil)
                } catch let error as MetricsStoreError {
                    continuation.resume(returning: error)
                } catch {
                    continuation.resume(returning: MetricsStoreError.writeFailed(file: "battery.json", reason: error.localizedDescription))
                }
            }
        }
    }

    func removeBatterySync(deviceID: String) throws {
        try queue.sync {
            try removeFileIfPresent(batteryURL(for: deviceID), label: "battery.json")
            protectedFiles[batteryURL(for: deviceID)] = nil
        }
    }

    // MARK: - Background retention

    func pruneFilesOnDisk(
        relativeTo now: Date,
        calendar: Calendar,
        batteryRetentionDays: Int
    ) async -> RetentionDiskSweepResult {
        await withCheckedContinuation { continuation in
            queue.async {
                var result = RetentionDiskSweepResult()
                defer { continuation.resume(returning: result) }
                do {
                    guard self.fileManager.fileExists(atPath: self.devicesRootURL.path),
                          try self.devicesRootURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
                    else { return }
                    let entries = try self.fileManager.contentsOfDirectory(
                        at: self.devicesRootURL,
                        includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                        options: [.skipsHiddenFiles]
                    )
                    for entry in entries {
                        do {
                            let info = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                            guard info.isDirectory == true, info.isSymbolicLink != true else { continue }
                            let id = entry.lastPathComponent
                            self.pruneFile(
                                at: self.historyURL(for: id), version: HistoryStoreFile.currentSchemaVersion,
                                key: \.schemaVersion, errors: &result.errors
                            ) { (file: HistoryStoreFile) in
                                let (kept, changed) = MetricsStore.pruneHistoryFile(file, relativeTo: now, calendar: calendar)
                                if changed {
                                    try self.writeHistoryLocked(kept, deviceID: id, expectedGeneration: nil, removeIfEmpty: true)
                                }
                            }
                            self.pruneFile(
                                at: self.batteryURL(for: id), version: BatteryStoreFile.currentSchemaVersion,
                                key: \.schemaVersion, errors: &result.errors
                            ) { (file: BatteryStoreFile) in
                                let (kept, changed) = MetricsStore.pruneBatteryFile(file, retentionDays: batteryRetentionDays, relativeTo: now)
                                if changed {
                                    try self.writeBatteryLocked(kept, deviceID: id, expectedGeneration: nil, removeIfEmpty: true)
                                }
                            }
                        } catch {
                            result.errors.append(error.localizedDescription)
                        }
                    }
                } catch {
                    result.errors.append(error.localizedDescription)
                }
            }
        }
    }

    private func pruneFile<T: Decodable>(
        at url: URL, version: Int, key: KeyPath<T, Int>, errors: inout [String],
        update: (T) throws -> Void
    ) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { return }
            let file = try readVersionedJSON(
                from: url, label: url.lastPathComponent, supportedVersion: version, versionKeyPath: key
            )
            try update(file)
        } catch {
            errors.append(error.localizedDescription)
        }
    }

    private func writeHistoryLocked(
        _ history: HistoryStoreFile,
        deviceID: String,
        expectedGeneration: UInt64?,
        removeIfEmpty: Bool
    ) throws {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        if let expectedGeneration, expectedGeneration != currentGeneration(for: kind) {
            return
        }
        if let error = protectedFiles[historyURL(for: deviceID)] { throw error }
        if removeIfEmpty && history.buckets.isEmpty {
            try validateDestination(historyURL(for: deviceID))
            try removeFileIfPresent(historyURL(for: deviceID), label: "history.json")
            return
        }
        try ensurePrivateDirectory(baseDirectory)
        try ensurePrivateDirectory(devicesRootURL)
        try ensurePrivateDirectory(deviceDirectory(for: deviceID))
        try writeJSON(history, to: historyURL(for: deviceID), label: "history.json")
    }

    private func writeBatteryLocked(
        _ battery: BatteryStoreFile,
        deviceID: String,
        expectedGeneration: UInt64?,
        removeIfEmpty: Bool
    ) throws {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        if let expectedGeneration, expectedGeneration != currentGeneration(for: kind) {
            return
        }
        if let error = protectedFiles[batteryURL(for: deviceID)] { throw error }
        if removeIfEmpty && battery.segments.isEmpty && battery.lastReading == nil {
            try validateDestination(batteryURL(for: deviceID))
            try removeFileIfPresent(batteryURL(for: deviceID), label: "battery.json")
            return
        }
        try ensurePrivateDirectory(baseDirectory)
        try ensurePrivateDirectory(devicesRootURL)
        try ensurePrivateDirectory(deviceDirectory(for: deviceID))
        try writeJSON(battery, to: batteryURL(for: deviceID), label: "battery.json")
    }

    private func removeFileIfPresent(_ url: URL, label: String) throws {
        if unlink(url.path) != 0 && errno != ENOENT {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
        trustedDigests[url] = nil
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        if !fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw MetricsStoreError.writeFailed(file: url.lastPathComponent, reason: error.localizedDescription)
            }
        }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func readVersionedJSON<T: Decodable>(
        from url: URL,
        label: String,
        supportedVersion: Int,
        versionKeyPath: KeyPath<T, Int>
    ) throws -> T {
        if let error = protectedFiles[url] { throw error }
        do {
            let data = try fileBytes(at: url)
            let file = try decodeFile(data, label: label, supportedVersion: supportedVersion, versionKeyPath: versionKeyPath)
            trustedDigests[url] = SHA256.hash(data: data)
            return file
        } catch let error as MetricsStoreError {
            protectedFiles[url] = error
            throw error
        }
    }

    private func fileBytes(at url: URL) throws -> Data {
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw CocoaError(.fileReadUnknown)
            }
            return try Data(contentsOf: url)
        } catch {
            throw MetricsStoreError.unreadableFile(file: url.lastPathComponent, reason: error.localizedDescription)
        }
    }

    // Called on the I/O queue immediately before automatic replacement or removal.
    // Revalidate changed bytes even if the file has the same size and modification time.
    private func validateDestination(_ url: URL) throws {
        if let error = protectedFiles[url] { throw error }
        let label = url.lastPathComponent
        do {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                if errno == ENOENT { return }
                throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
            }
            let data = try fileBytes(at: url)
            guard trustedDigests[url] != SHA256.hash(data: data) else { return }
            switch label {
            case "history.json":
                let _: HistoryStoreFile = try decodeFile(data, label: label, supportedVersion: HistoryStoreFile.currentSchemaVersion, versionKeyPath: \.schemaVersion)
            case "battery.json":
                let _: BatteryStoreFile = try decodeFile(data, label: label, supportedVersion: BatteryStoreFile.currentSchemaVersion, versionKeyPath: \.schemaVersion)
            case "index.json":
                let _: MetricsIndexFile = try decodeFile(data, label: label, supportedVersion: MetricsIndexFile.currentSchemaVersion, versionKeyPath: \.schemaVersion)
            default:
                throw MetricsStoreError.unreadableFile(file: label, reason: "unknown data type")
            }
        } catch let error as MetricsStoreError {
            protectedFiles[url] = error
            throw error
        }
    }

    private func decodeFile<T: Decodable>(
        _ data: Data,
        label: String,
        supportedVersion: Int,
        versionKeyPath: KeyPath<T, Int>
    ) throws -> T {
        let decoder = makeDecoder()

        // Check schema version first so a future version with new fields gives a clear version error.
        if let envelope = try? decoder.decode(SchemaEnvelope.self, from: data),
           envelope.schemaVersion != supportedVersion
        {
            throw MetricsStoreError.unsupportedSchemaVersion(
                file: label,
                found: envelope.schemaVersion,
                supported: supportedVersion
            )
        }

        do {
            let decoded = try decoder.decode(T.self, from: data)
            let version = decoded[keyPath: versionKeyPath]
            guard version == supportedVersion else {
                throw MetricsStoreError.unsupportedSchemaVersion(
                    file: label,
                    found: version,
                    supported: supportedVersion
                )
            }
            return decoded
        } catch let error as MetricsStoreError {
            throw error
        } catch {
            throw MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL, label: String) throws {
        let data: Data
        do {
            data = try makeEncoder().encode(value)
        } catch {
            throw MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
        }
        try atomicPrivateWrite(data, to: url, label: label)
    }

    /// Writes `data` to a `0o600` temp file in the same directory, calls `fsync`, and atomically renames.
    private func atomicPrivateWrite(_ data: Data, to destination: URL, label: String) throws {
        let dir = destination.deletingLastPathComponent()
        let tempName = ".\(destination.lastPathComponent).\(UUID().uuidString).tmp"
        let tempURL = dir.appendingPathComponent(tempName)

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            throw MetricsStoreError.writeFailed(file: label, reason: reason)
        }

        var writeError: String?
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = String(cString: strerror(errno))
                    break
                }
                offset += written
                remaining -= written
            }
        }

        if writeError == nil && fsync(fd) != 0 {
            writeError = String(cString: strerror(errno))
        }
        close(fd)

        if let writeError {
            try? fileManager.removeItem(at: tempURL)
            throw MetricsStoreError.writeFailed(file: label, reason: writeError)
        }

        if destination != saltURL {
            do {
                try validateDestination(destination)
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
        }
        if rename(tempURL.path, destination.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? fileManager.removeItem(at: tempURL)
            throw MetricsStoreError.writeFailed(file: label, reason: reason)
        }
        if destination != saltURL { trustedDigests[destination] = SHA256.hash(data: data) }
    }
}

private struct SchemaEnvelope: Decodable {
    let schemaVersion: Int
}

// MARK: - Sample Fixtures (Used ONLY when sample == true)

enum MetricsSampleFixtures {
    static let sampleDeviceID = "sample-wh1000xm6"
    static let sampleDeviceAlias = "WH-1000XM6"

    static func makeDevice(now: Date) -> MetricsDeviceRecord {
        MetricsDeviceRecord(
            id: sampleDeviceID,
            alias: sampleDeviceAlias,
            historyEnabled: true,
            historyPaused: false,
            batteryEnabled: true,
            batteryPaused: false,
            createdAt: now.addingTimeInterval(-14 * 86_400),
            lastSeenAt: now
        )
    }

    /// Generates realistic sample listening buckets anchored around `now` so Day, Week, and Month
    /// views always match the approved sample design (2h today, ~18h 30m this week, month totals).
    static func makeHistoryBuckets(now: Date, timeZone: TimeZone) -> [HourBucket] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = 2 // Monday
        let todayStart = cal.startOfDay(for: now)

        var buckets: [HourBucket] = []

        func add(dayOffset: Int, hour: Int, minutes: Int) {
            guard minutes > 0,
                  let dayDate = cal.date(byAdding: .day, value: dayOffset, to: todayStart),
                  let hourDate = cal.date(bySettingHour: hour, minute: 0, second: 0, of: dayDate)
            else { return }
            let comps = cal.dateComponents([.year, .month, .day, .hour], from: hourDate)
            guard let y = comps.year, let m = comps.month, let d = comps.day, let h = comps.hour else { return }
            let key = HourBucketKey(
                year: y,
                month: m,
                day: d,
                hour: h,
                utcOffsetSeconds: timeZone.secondsFromGMT(for: hourDate)
            )
            buckets.append(HourBucket(key: key, seconds: min(Double(minutes) * 60.0, HourBucket.maxSecondsPerHour)))
        }

        // Today: 2h total (30m in 08-12, 60m in 12-16, 30m in 16-20)
        add(dayOffset: 0, hour: 9, minutes: 30)
        add(dayOffset: 0, hour: 13, minutes: 60)
        add(dayOffset: 0, hour: 17, minutes: 30)

        // Prior days in the current week / month for Week and Month charts
        let priorDailyMinutes: [(Int, [Int])] = [
            (-1, [45, 45]),         // 1h 30m
            (-2, [60, 60, 60]),     // 3h
            (-3, [60, 60, 60, 60]), // 4h
            (-4, [60, 60, 30]),     // 2h 30m
            (-5, [60, 60, 60, 30]), // 3h 30m
            (-6, [60, 60]),         // 2h
            (-8, [60, 60, 60]),
            (-9, [60, 60, 45]),
            (-10, [60, 60, 60]),
        ]
        for (offset, hoursList) in priorDailyMinutes {
            for (idx, mins) in hoursList.enumerated() {
                add(dayOffset: offset, hour: 10 + idx, minutes: mins)
            }
        }
        return buckets
    }

    /// Validated sample battery discharge segments yielding a 14-17h until 10% forecast at 62%.
    static func makeBatteryFile(now: Date) -> BatteryStoreFile {
        // Remaining from 62% to 10% = 52%.
        // 3 independent groups of 10% each:
        // - Fastest: 10% in 2.75h (~3.636%/h) -> 52 / 3.636 = 14.3h -> floor = 14h
        // - Median:  10% in 3.00h (~3.333%/h) -> 52 / 3.333 = 15.6h
        // - Slowest: 10% in 3.15h (~3.175%/h) -> 52 / 3.175 = 16.38h -> ceil = 17h
        let segments: [DischargeSegment] = [
            DischargeSegment(recordedAt: now.addingTimeInterval(-6 * 86_400), durationSeconds: 2.75 * 3600, dropPercent: 10),
            DischargeSegment(recordedAt: now.addingTimeInterval(-4 * 86_400), durationSeconds: 3.00 * 3600, dropPercent: 10),
            DischargeSegment(recordedAt: now.addingTimeInterval(-2 * 86_400), durationSeconds: 3.15 * 3600, dropPercent: 10),
        ]
        return BatteryStoreFile(
            segments: segments,
            lastReading: BatteryReadingRecord(percent: 62, charging: false, recordedAt: now)
        )
    }

    static var sampleCalibration: BatteryCalibrationStatus {
        .validated(BatteryCalibrationReport(runs: [
            BatteryHeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.4),
            BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 13, actualHoursToEndpoint: 11.8),
            BatteryHeldOutRun(predictedLowHours: 18, predictedHighHours: 22, actualHoursToEndpoint: 20.1),
            BatteryHeldOutRun(predictedLowHours: 8, predictedHighHours: 10, actualHoursToEndpoint: 9.0),
            BatteryHeldOutRun(predictedLowHours: 12, predictedHighHours: 15, actualHoursToEndpoint: 13.7),
        ]))
    }
}
