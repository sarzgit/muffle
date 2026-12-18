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
}

// MARK: - Local Versioned Atomic Store

/// Manages private-to-user versioned JSON files under Application Support/Muffle/Metrics.
///
/// Safety guarantees:
/// - Directories are created with `0o700` permissions; files are written atomically with `0o600`.
/// - Raw Bluetooth addresses are never stored; a local `0o600` salt hashes addresses via HMAC-SHA256.
/// - Corrupt or newer-schema files are never overwritten or reset; errors are surfaced to the caller.
/// - Pending saves are tracked by generation and cancelled immediately on clear.
@MainActor
final class MetricsStore {
    let baseDirectory: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Per-resource generation counter used to reject stale saves after clears.
    private var saveGenerations: [MetricsDataKind: UInt64] = [:]
    private struct PendingSave {
        let task: Task<Void, Never>
        let generation: UInt64
        let write: @MainActor (UInt64) -> Void
    }
    private var pendingSaveTasks: [MetricsDataKind: PendingSave] = [:]
    private var cachedSalt: Data?

    /// Non-nil when a file could not be read or written; files on disk are preserved intact.
    private(set) var lastError: String?

    init(baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.baseDirectory = appSupport
                .appendingPathComponent("Muffle", isDirectory: true)
                .appendingPathComponent("Metrics", isDirectory: true)
        }
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    // MARK: - Paths

    private var saltURL: URL { baseDirectory.appendingPathComponent("salt.key") }
    private var indexURL: URL { baseDirectory.appendingPathComponent("index.json") }

    private func deviceDirectory(for deviceID: String) -> URL {
        baseDirectory
            .appendingPathComponent("devices", isDirectory: true)
            .appendingPathComponent(deviceID, isDirectory: true)
    }

    func historyURL(for deviceID: String) -> URL {
        deviceDirectory(for: deviceID).appendingPathComponent("history.json")
    }

    func batteryURL(for deviceID: String) -> URL {
        deviceDirectory(for: deviceID).appendingPathComponent("battery.json")
    }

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
        try ensurePrivateDirectory(baseDirectory)
        if fileManager.fileExists(atPath: saltURL.path) {
            do {
                let data = try Data(contentsOf: saltURL)
                if data.count >= 32 {
                    cachedSalt = data
                    return data
                }
                let error = MetricsStoreError.unreadableFile(file: "salt.key", reason: "key truncated")
                lastError = error.localizedDescription
                throw error
            } catch let error as MetricsStoreError {
                throw error
            } catch {
                let storeError = MetricsStoreError.unreadableFile(file: "salt.key", reason: error.localizedDescription)
                lastError = storeError.localizedDescription
                throw storeError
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
        cachedSalt = data
        return data
    }

    // MARK: - Index

    func loadIndex() throws -> MetricsIndexFile {
        guard fileManager.fileExists(atPath: indexURL.path) else {
            return MetricsIndexFile()
        }
        let file: MetricsIndexFile = try readVersionedJSON(
            from: indexURL,
            label: "index.json",
            supportedVersion: MetricsIndexFile.currentSchemaVersion,
            versionKeyPath: \.schemaVersion
        )
        return file
    }

    func saveIndex(_ index: MetricsIndexFile) throws {
        try ensurePrivateDirectory(baseDirectory)
        try writeJSON(index, to: indexURL, label: "index.json")
    }

    // MARK: - History

    func loadHistory(deviceID: String) throws -> HistoryStoreFile {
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

    func saveHistory(_ history: HistoryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        if let generation, generation != currentGeneration(for: kind) {
            return
        }
        try ensurePrivateDirectory(baseDirectory)
        try ensurePrivateDirectory(baseDirectory.appendingPathComponent("devices", isDirectory: true))
        try ensurePrivateDirectory(deviceDirectory(for: deviceID))
        try writeJSON(history, to: historyURL(for: deviceID), label: "history.json")
    }

    func clearHistory(deviceID: String) throws {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        cancelPendingSave(for: kind)
        bumpGeneration(for: kind)
        let url = historyURL(for: deviceID)
        if fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                let storeError = MetricsStoreError.writeFailed(file: "history.json", reason: error.localizedDescription)
                lastError = storeError.localizedDescription
                throw storeError
            }
        }
    }

    // MARK: - Battery

    func loadBattery(deviceID: String) throws -> BatteryStoreFile {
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

    func saveBattery(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        if let generation, generation != currentGeneration(for: kind) {
            return
        }
        try ensurePrivateDirectory(baseDirectory)
        try ensurePrivateDirectory(baseDirectory.appendingPathComponent("devices", isDirectory: true))
        try ensurePrivateDirectory(deviceDirectory(for: deviceID))
        try writeJSON(battery, to: batteryURL(for: deviceID), label: "battery.json")
    }

    func clearBattery(deviceID: String) throws {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        cancelPendingSave(for: kind)
        bumpGeneration(for: kind)
        let url = batteryURL(for: deviceID)
        if fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                let storeError = MetricsStoreError.writeFailed(file: "battery.json", reason: error.localizedDescription)
                lastError = storeError.localizedDescription
                throw storeError
            }
        }
    }

    // MARK: - Deferred Save Scheduling & Cancellation

    func currentGeneration(for kind: MetricsDataKind) -> UInt64 {
        saveGenerations[kind] ?? 0
    }

    @discardableResult
    func bumpGeneration(for kind: MetricsDataKind) -> UInt64 {
        let next = (saveGenerations[kind] ?? 0) &+ 1
        saveGenerations[kind] = next
        return next
    }

    /// Schedules a coalesced save that automatically aborts if cancelled or superseded by a clear.
    func scheduleSave(
        kind: MetricsDataKind,
        delay: Duration = .milliseconds(250),
        operation: @escaping @MainActor (UInt64) -> Void
    ) {
        pendingSaveTasks[kind]?.task.cancel()
        let generation = currentGeneration(for: kind)
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self, !Task.isCancelled else { return }
            self.pendingSaveTasks[kind] = nil
            guard self.currentGeneration(for: kind) == generation else { return }
            operation(generation)
        }
        pendingSaveTasks[kind] = PendingSave(task: task, generation: generation, write: operation)
    }

    func flushPendingSaves() {
        let pending = pendingSaveTasks
        cancelAllPendingSaves()
        for (kind, save) in pending where currentGeneration(for: kind) == save.generation {
            save.write(save.generation)
        }
    }

    func cancelPendingSave(for kind: MetricsDataKind) {
        pendingSaveTasks[kind]?.task.cancel()
        pendingSaveTasks[kind] = nil
    }

    func cancelAllPendingSaves() {
        for save in pendingSaveTasks.values {
            save.task.cancel()
        }
        pendingSaveTasks.removeAll()
    }

    var pendingSaveCount: Int { pendingSaveTasks.count }

    // MARK: - Retention Pruning

    static func pruneHistoryBuckets(_ buckets: [HourBucket], relativeTo now: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> [HourBucket] {
        guard let cutoff = calendar.date(byAdding: .month, value: -12, to: now) else {
            return buckets
        }
        return buckets.filter { bucket in
            guard let start = bucket.key.utcStartDate else { return false }
            // Keep any bucket whose hour end is at or after the 12-month cutoff.
            return start.addingTimeInterval(HourBucket.maxSecondsPerHour) >= cutoff && bucket.seconds > 0
        }
    }

    static func pruneBatterySegments(_ segments: [DischargeSegment], retentionDays: Int = 30, relativeTo now: Date) -> [DischargeSegment] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400.0)
        return segments.filter { segment in
            segment.recordedAt >= cutoff && segment.durationSeconds > 0 && segment.dropPercent >= 0
        }
    }

    // MARK: - Low-Level Private Atomic I/O

    private func ensurePrivateDirectory(_ url: URL) throws {
        if !fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                let storeError = MetricsStoreError.writeFailed(file: url.lastPathComponent, reason: error.localizedDescription)
                lastError = storeError.localizedDescription
                throw storeError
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
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let storeError = MetricsStoreError.unreadableFile(file: label, reason: error.localizedDescription)
            lastError = storeError.localizedDescription
            throw storeError
        }

        // Check schema version first so a future version with new fields gives a clear version error.
        if let envelope = try? decoder.decode(SchemaEnvelope.self, from: data),
           envelope.schemaVersion != supportedVersion
        {
            let storeError = MetricsStoreError.unsupportedSchemaVersion(
                file: label,
                found: envelope.schemaVersion,
                supported: supportedVersion
            )
            lastError = storeError.localizedDescription
            throw storeError
        }

        do {
            let decoded = try decoder.decode(T.self, from: data)
            let version = decoded[keyPath: versionKeyPath]
            guard version == supportedVersion else {
                let storeError = MetricsStoreError.unsupportedSchemaVersion(
                    file: label,
                    found: version,
                    supported: supportedVersion
                )
                lastError = storeError.localizedDescription
                throw storeError
            }
            return decoded
        } catch let error as MetricsStoreError {
            throw error
        } catch {
            let storeError = MetricsStoreError.unreadableFile(file: label, reason: "corrupt JSON")
            lastError = storeError.localizedDescription
            throw storeError
        }
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL, label: String) throws {
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            let storeError = MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
            lastError = storeError.localizedDescription
            throw storeError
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
            let storeError = MetricsStoreError.writeFailed(file: label, reason: reason)
            lastError = storeError.localizedDescription
            throw storeError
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
            let storeError = MetricsStoreError.writeFailed(file: label, reason: writeError)
            lastError = storeError.localizedDescription
            throw storeError
        }

        if rename(tempURL.path, destination.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? fileManager.removeItem(at: tempURL)
            let storeError = MetricsStoreError.writeFailed(file: label, reason: reason)
            lastError = storeError.localizedDescription
            throw storeError
        }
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
