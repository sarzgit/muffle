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

    /// Integrity failures permanently protect the target file against automatic overwrite until
    /// an explicit user clear; retryable write failures leave the previous trust state intact (A-S3-05).
    var isIntegrityFailure: Bool {
        switch self {
        case .unsupportedSchemaVersion, .unreadableFile: return true
        case .writeFailed: return false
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

struct RetentionDiskSweepError: Sendable, Equatable {
    let kind: MetricsDataKind?
    let generation: UInt64?
    let message: String
}

struct RetentionDiskSweepResult: Sendable {
    var fileErrors: [RetentionDiskSweepError] = []
    var errors: [String] { fileErrors.map(\.message) }
}

package enum StoreCommitAction: Sendable {
    case create(URL)
    case replace(URL)
    case remove(URL)
}

package enum StoreInterruptStage: Sendable {
    case beforeFsync
    case beforeCommit
    case beforeSwap
    case afterSwapBeforeUnlink
}

struct IndexCommitOutcome: Sendable {
    let cleanupWarning: String?
    let integrityConflict: MetricsStoreError?
}

// MARK: - Local Versioned Atomic Store

/// Manages private-to-user versioned JSON files under Application Support/Muffle/Metrics.
///
/// Safety guarantees:
/// - Directories are created with `0o700` permissions; files are written atomically with `0o600`.
/// - Raw Bluetooth addresses are never stored; a local `0o600` salt hashes addresses via HMAC-SHA256.
/// - Corrupt, newer-schema, externally replaced, or externally removed files fail closed and are preserved.
/// - Pending saves and background retention sweeps are tracked by generation and serialized on a dedicated
///   utility I/O queue; atomic `renameatx_np(RENAME_EXCL)` / `renameatx_np(RENAME_SWAP)` commits
///   verify displaced bytes before advancing trust so concurrent external changes cannot be clobbered.
@MainActor
final class MetricsStore {
    private let io: StoreIO

    private struct PendingSave {
        var task: Task<Void, Never>?
        let generation: UInt64
        let flushNow: @MainActor (UInt64) -> Bool
    }
    private var pendingSaveTasks: [MetricsDataKind: PendingSave] = [:]
    private var cachedSalt: Data?

    /// Non-nil when a file could not be read or written; files on disk are preserved intact.
    private(set) var lastError: String?
    private var lastErrorKind: MetricsDataKind?

    private func setLastError(_ message: String, kind: MetricsDataKind?) {
        lastError = message
        lastErrorKind = kind
    }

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
        self.io = StoreIO(baseDirectory: resolvedDirectory, fileManager: fileManager)
    }

    // MARK: - Test-Only Fault-Injection & Deterministic Interleaving Hooks

    package var beforeCommitHook: (@Sendable (StoreCommitAction) -> Void)? {
        get { io.beforeCommitHook }
        set { io.beforeCommitHook = newValue }
    }

    package var beforeTrustAdvanceHook: (@Sendable (StoreCommitAction) -> Void)? {
        get { io.beforeTrustAdvanceHook }
        set { io.beforeTrustAdvanceHook = newValue }
    }

    package var beforeFinalCleanupUnlinkHook: (@Sendable (URL, String) -> Void)? {
        get { io.beforeFinalCleanupUnlinkHook }
        set { io.beforeFinalCleanupUnlinkHook = newValue }
    }

    package var afterFinalCleanupDigestHook: (@Sendable (URL, String) -> Void)? {
        get { io.afterFinalCleanupDigestHook }
        set { io.afterFinalCleanupDigestHook = newValue }
    }

    package var beforeSaltPublishVerifyHook: (@Sendable (URL) -> Void)? {
        get { io.beforeSaltPublishVerifyHook }
        set { io.beforeSaltPublishVerifyHook = newValue }
    }

    package var beforeErrorCleanupHook: (@Sendable (URL, String) -> Void)? {
        get { io.beforeErrorCleanupHook }
        set { io.beforeErrorCleanupHook = newValue }
    }

    package var beforeExplicitRemoveHook: (@Sendable (URL) -> Void)? {
        get { io.beforeExplicitRemoveHook }
        set { io.beforeExplicitRemoveHook = newValue }
    }

    package var beforeSweepPublishHook: (@MainActor () async -> Void)?

    package var beforeSweepDeviceBatteryHook: (@Sendable (String) -> Void)? {
        get { io.beforeSweepDeviceBatteryHook }
        set { io.beforeSweepDeviceBatteryHook = newValue }
    }

    package var onSweepBatteryGenCapturedHook: (@Sendable (String, UInt64) -> Void)? {
        get { io.onSweepBatteryGenCapturedHook }
        set { io.onSweepBatteryGenCapturedHook = newValue }
    }

    package var beforeRemoveSyncQueueHook: (@Sendable (MetricsDataKind) -> Void)? {
        get { io.beforeRemoveSyncQueueHook }
        set { io.beforeRemoveSyncQueueHook = newValue }
    }

    package var failNextCleanupUnlink: Bool {
        get { io.failNextCleanupUnlink }
        set { io.failNextCleanupUnlink = newValue }
    }

    package var failNextOwnedRename: Bool {
        get { io.failNextOwnedRename }
        set { io.failNextOwnedRename = newValue }
    }

    package var failNextFsync: Bool {
        get { io.failNextFsync }
        set { io.failNextFsync = newValue }
    }

    package var afterFinalDisplacedReadHook: (@Sendable (URL) -> Void)? {
        get { io.afterFinalDisplacedReadHook }
        set { io.afterFinalDisplacedReadHook = newValue }
    }

    package var afterPreChmodCanonicalVerifyHook: (@Sendable (URL) -> Void)? {
        get { io.afterPreChmodCanonicalVerifyHook }
        set { io.afterPreChmodCanonicalVerifyHook = newValue }
    }

    package var afterRemovalDisplacedVerifyHook: (@Sendable (URL) -> Void)? {
        get { io.afterRemovalDisplacedVerifyHook }
        set { io.afterRemovalDisplacedVerifyHook = newValue }
    }

    package var afterFailedPromotionStagedVerifyHook: (@Sendable (URL) -> Void)? {
        get { io.afterFailedPromotionStagedVerifyHook }
        set { io.afterFailedPromotionStagedVerifyHook = newValue }
    }

    package var afterReadDecodeHook: (@Sendable (URL) -> Void)? {
        get { io.afterReadDecodeHook }
        set { io.afterReadDecodeHook = newValue }
    }

    package var beforeRemovalOwnedRenameHook: (@Sendable (URL) -> Void)? {
        get { io.beforeRemovalOwnedRenameHook }
        set { io.beforeRemovalOwnedRenameHook = newValue }
    }

    package var beforeSwapResolutionCheckHook: (@Sendable (URL, String) -> Void)? {
        get { io.beforeSwapResolutionCheckHook }
        set { io.beforeSwapResolutionCheckHook = newValue }
    }

    package var failNextDisplacedChmod: Bool {
        get { io.failNextDisplacedChmod }
        set { io.failNextDisplacedChmod = newValue }
    }

    package var failNextConflictRename: Bool {
        get { io.failNextConflictRename }
        set { io.failNextConflictRename = newValue }
    }

    package var failNextCommitSwap: Bool {
        get { io.failNextCommitSwap }
        set { io.failNextCommitSwap = newValue }
    }

    package var failNextReverseRollbackSwap: Bool {
        get { io.failNextReverseRollbackSwap }
        set { io.failNextReverseRollbackSwap = newValue }
    }

    package var failNextInitialStageRename: Bool {
        get { io.failNextInitialStageRename }
        set { io.failNextInitialStageRename = newValue }
    }

    package var failNextDirFsync: Bool {
        get { io.failNextDirFsync }
        set { io.failNextDirFsync = newValue }
    }

    package var failNextCreatedInodeCapture: Bool {
        get { io.failNextCreatedInodeCapture }
        set { io.failNextCreatedInodeCapture = newValue }
    }

    package var failDirectoryEnumerationAfterFirstEntryHook: (@Sendable (URL) -> Int32?)? {
        get { io.failDirectoryEnumerationAfterFirstEntryHook }
        set { io.failDirectoryEnumerationAfterFirstEntryHook = newValue }
    }

    package var directoryEntryOrderHook: (@Sendable (URL, [String]) -> [String])? {
        get { io.directoryEntryOrderHook }
        set { io.directoryEntryOrderHook = newValue }
    }

    package var beforeRollbackCheckHook: (@Sendable (URL) -> Void)? {
        get { io.beforeRollbackCheckHook }
        set { io.beforeRollbackCheckHook = newValue }
    }

    package var beforeRollbackSwapHook: (@Sendable (URL) -> Void)? {
        get { io.beforeRollbackSwapHook }
        set { io.beforeRollbackSwapHook = newValue }
    }

    package var beforePostRollbackReadHook: (@Sendable (URL) -> Void)? {
        get { io.beforePostRollbackReadHook }
        set { io.beforePostRollbackReadHook = newValue }
    }

    package var beforeRemoveRollbackHook: (@Sendable (URL) -> Void)? {
        get { io.beforeRemoveRollbackHook }
        set { io.beforeRemoveRollbackHook = newValue }
    }

    package var beforeSyncPersistHook: (@Sendable (URL) -> Void)? {
        get { io.beforeSyncPersistHook }
        set { io.beforeSyncPersistHook = newValue }
    }

    package var interruptAtStage: StoreInterruptStage? {
        get { io.interruptAtStage }
        set { io.interruptAtStage = newValue }
    }

    package var failNextWriteError: String? {
        get { io.failNextWriteError }
        set { io.failNextWriteError = newValue }
    }

    package var failNextChmod: Bool {
        get { io.failNextChmod }
        set { io.failNextChmod = newValue }
    }

    // MARK: - Paths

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

    // MARK: - Salt & Device ID

    func deviceID(forRawAddress rawAddress: String) throws -> String {
        let salt = try loadOrCreateSalt()
        return DeviceIdentity.deriveDeviceID(rawAddress: rawAddress, salt: salt)
    }

    private func loadOrCreateSalt() throws -> Data {
        if let cachedSalt { return cachedSalt }
        do {
            let (data, warning) = try io.loadOrCreateSaltSync()
            cachedSalt = data
            if let warning {
                setLastError(warning, kind: nil)
            }
            return data
        } catch let error as MetricsStoreError {
            setLastError(error.localizedDescription, kind: nil)
            throw error
        }
    }

    // MARK: - Index

    func loadIndex() throws -> MetricsIndexFile {
        do {
            return try io.loadIndexSync()
        } catch let error as MetricsStoreError {
            setLastError(error.localizedDescription, kind: .index)
            throw error
        }
    }

    @discardableResult
    func commitIndexWithOutcome(_ index: MetricsIndexFile) throws -> IndexCommitOutcome {
        do {
            let outcome = try io.saveIndexCommitSync(index)
            if let conflict = outcome.integrityConflict {
                setLastError(conflict.localizedDescription, kind: .index)
            } else if let warning = outcome.cleanupWarning {
                setLastError(warning, kind: .index)
            }
            return outcome
        } catch let error as MetricsStoreError {
            setLastError(error.localizedDescription, kind: .index)
            throw error
        }
    }

    @discardableResult
    func saveIndexWithCleanupWarning(_ index: MetricsIndexFile) throws -> String? {
        let outcome = try commitIndexWithOutcome(index)
        if let conflict = outcome.integrityConflict {
            throw conflict
        }
        return outcome.cleanupWarning
    }

    func saveIndex(_ index: MetricsIndexFile) throws {
        _ = try saveIndexWithCleanupWarning(index)
    }

    // MARK: - History

    func loadHistory(deviceID: String) throws -> HistoryStoreFile {
        do {
            return try io.loadHistorySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            setLastError(error.localizedDescription, kind: .history(deviceID: deviceID))
            throw error
        }
    }

    func saveHistory(_ history: HistoryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        do {
            if let warning = try io.saveHistorySync(history, deviceID: deviceID, expectedGeneration: generation),
               generation == nil || currentGeneration(for: kind) == generation {
                setLastError(warning, kind: kind)
            }
        } catch let error as MetricsStoreError {
            if generation == nil || currentGeneration(for: kind) == generation {
                setLastError(error.localizedDescription, kind: kind)
            }
            throw error
        }
    }

    func persistHistoryAsync(_ history: HistoryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) async -> (error: MetricsStoreError?, cleanupWarning: String?) {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        let (error, warning) = await io.persistHistoryAsync(history, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        if let error, currentGeneration(for: kind) == generation {
            setLastError(error.localizedDescription, kind: kind)
        } else if let warning, currentGeneration(for: kind) == generation {
            setLastError(warning, kind: kind)
        }
        return (error, warning)
    }

    @discardableResult
    func persistHistorySync(_ history: HistoryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) throws -> String? {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        do {
            let warning = try io.persistHistorySync(history, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
            if let warning, currentGeneration(for: kind) == generation {
                setLastError(warning, kind: kind)
            }
            return warning
        } catch let error as MetricsStoreError {
            if currentGeneration(for: kind) == generation {
                setLastError(error.localizedDescription, kind: kind)
            }
            throw error
        }
    }

    @discardableResult
    func clearHistory(deviceID: String) throws -> String? {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        let priorError = protectionError(for: kind)
        let priorPending = pendingSaveTasks.removeValue(forKey: kind)
        priorPending?.task?.cancel()
        bumpGeneration(for: kind)
        do {
            let cleanupWarning = try io.removeHistorySync(deviceID: deviceID)
            if let cleanupWarning {
                setLastError(cleanupWarning, kind: kind)
            } else if lastErrorKind == kind || (priorError != nil && lastError == priorError) {
                lastError = remainingProtectionError
                lastErrorKind = nil
            }
            return cleanupWarning
        } catch let error as MetricsStoreError {
            // Preserve pending flush callback under the current generation when clear fails retryably
            // BEFORE canonical deletion so shutdown never drops an in-memory observation (A-S3-52).
            if let priorPending, !error.isIntegrityFailure,
               pendingSaveTasks[kind] == nil, protectionError(for: kind) == nil {
                pendingSaveTasks[kind] = PendingSave(
                    task: nil,
                    generation: currentGeneration(for: kind),
                    flushNow: priorPending.flushNow
                )
            }
            setLastError(error.localizedDescription, kind: kind)
            throw error
        }
    }

    // MARK: - Battery

    func loadBattery(deviceID: String) throws -> BatteryStoreFile {
        do {
            return try io.loadBatterySync(deviceID: deviceID)
        } catch let error as MetricsStoreError {
            setLastError(error.localizedDescription, kind: .battery(deviceID: deviceID))
            throw error
        }
    }

    func saveBattery(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64? = nil) throws {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        do {
            if let warning = try io.saveBatterySync(battery, deviceID: deviceID, expectedGeneration: generation),
               generation == nil || currentGeneration(for: kind) == generation {
                setLastError(warning, kind: kind)
            }
        } catch let error as MetricsStoreError {
            if generation == nil || currentGeneration(for: kind) == generation {
                setLastError(error.localizedDescription, kind: kind)
            }
            throw error
        }
    }

    func persistBatteryAsync(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) async -> (error: MetricsStoreError?, cleanupWarning: String?) {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        let (error, warning) = await io.persistBatteryAsync(battery, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
        if let error, currentGeneration(for: kind) == generation {
            setLastError(error.localizedDescription, kind: kind)
        } else if let warning, currentGeneration(for: kind) == generation {
            setLastError(warning, kind: kind)
        }
        return (error, warning)
    }

    @discardableResult
    func persistBatterySync(_ battery: BatteryStoreFile, deviceID: String, generation: UInt64, removeIfEmpty: Bool = false) throws -> String? {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        do {
            let warning = try io.persistBatterySync(battery, deviceID: deviceID, expectedGeneration: generation, removeIfEmpty: removeIfEmpty)
            if let warning, currentGeneration(for: kind) == generation {
                setLastError(warning, kind: kind)
            }
            return warning
        } catch let error as MetricsStoreError {
            if currentGeneration(for: kind) == generation {
                setLastError(error.localizedDescription, kind: kind)
            }
            throw error
        }
    }

    @discardableResult
    func clearBattery(deviceID: String) throws -> String? {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        let priorError = protectionError(for: kind)
        let priorPending = pendingSaveTasks.removeValue(forKey: kind)
        priorPending?.task?.cancel()
        bumpGeneration(for: kind)
        do {
            let cleanupWarning = try io.removeBatterySync(deviceID: deviceID)
            if let cleanupWarning {
                setLastError(cleanupWarning, kind: kind)
            } else if lastErrorKind == kind || (priorError != nil && lastError == priorError) {
                lastError = remainingProtectionError
                lastErrorKind = nil
            }
            return cleanupWarning
        } catch let error as MetricsStoreError {
            // Preserve pending flush callback under the current generation when clear fails retryably
            // BEFORE canonical deletion so shutdown never drops an in-memory observation (A-S3-52).
            if let priorPending, !error.isIntegrityFailure,
               pendingSaveTasks[kind] == nil, protectionError(for: kind) == nil {
                pendingSaveTasks[kind] = PendingSave(
                    task: nil,
                    generation: currentGeneration(for: kind),
                    flushNow: priorPending.flushNow
                )
            }
            setLastError(error.localizedDescription, kind: kind)
            throw error
        }
    }

    // MARK: - Background Retention Enforcement

    func pruneFilesOnDisk(
        relativeTo now: Date,
        calendar: Calendar,
        batteryRetentionDays: Int
    ) async -> RetentionDiskSweepResult {
        let raw = await io.pruneFilesOnDisk(
            relativeTo: now,
            calendar: calendar,
            batteryRetentionDays: batteryRetentionDays
        )
        if let hook = beforeSweepPublishHook {
            await hook()
        }
        // Drop errors for files whose generation advanced (e.g., via explicit clear) before publication (A-S3-05).
        let active = raw.fileErrors.filter { entry in
            guard let kind = entry.kind, let gen = entry.generation else { return true }
            return currentGeneration(for: kind) == gen
        }
        let filtered = RetentionDiskSweepResult(fileErrors: active)
        if let first = filtered.fileErrors.first {
            setLastError(first.message, kind: first.kind)
        }
        return filtered
    }

    /// Waits for any currently-executing background I/O block to finish (used on clean shutdown).
    func drainIO() {
        io.drainSync()
    }

    // MARK: - Deferred Save Scheduling & Cancellation

    nonisolated func currentGeneration(for kind: MetricsDataKind) -> UInt64 {
        io.currentGeneration(for: kind)
    }

    @discardableResult
    func bumpGeneration(for kind: MetricsDataKind) -> UInt64 {
        io.bumpGeneration(for: kind)
    }

    /// Schedules a coalesced debounced save that runs off the main thread and automatically aborts
    /// if cancelled or superseded by a clear, retention prune, or newer save.
    /// Callbacks return `true` when committed/settled or `false` on a transient retryable failure so
    /// the dirty generation stays pending for subsequent flush or shutdown (A-S3-05).
    func scheduleSave(
        kind: MetricsDataKind,
        delay: Duration = .milliseconds(250),
        asyncWrite: @escaping @MainActor (UInt64) async -> Bool,
        syncFlush: @escaping @MainActor (UInt64) -> Bool
    ) {
        pendingSaveTasks[kind]?.task?.cancel()
        let generation = bumpGeneration(for: kind)
        let task = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self, !Task.isCancelled else { return }
            guard self.currentGeneration(for: kind) == generation else { return }
            let settled = await asyncWrite(generation)
            if self.pendingSaveTasks[kind]?.generation == generation {
                if settled {
                    self.pendingSaveTasks[kind] = nil
                } else {
                    self.pendingSaveTasks[kind]?.task = nil
                }
            }
        }
        pendingSaveTasks[kind] = PendingSave(task: task, generation: generation, flushNow: syncFlush)
    }

    func scheduleSave(
        kind: MetricsDataKind,
        delay: Duration = .milliseconds(250),
        asyncWrite: @escaping @MainActor (UInt64) async -> Void,
        syncFlush: @escaping @MainActor (UInt64) -> Void
    ) {
        scheduleSave(
            kind: kind,
            delay: delay,
            asyncWrite: { gen in await asyncWrite(gen); return true },
            syncFlush: { gen in syncFlush(gen); return true }
        )
    }

    /// Marks an already-attempted direct save as dirty for retry on the next flush or shutdown (A-S3-05).
    func retainDirtySave(
        kind: MetricsDataKind,
        generation: UInt64,
        syncFlush: @escaping @MainActor (UInt64) -> Bool
    ) {
        guard currentGeneration(for: kind) == generation else { return }
        pendingSaveTasks[kind]?.task?.cancel()
        pendingSaveTasks[kind] = PendingSave(task: nil, generation: generation, flushNow: syncFlush)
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
        save.task?.cancel()
        if currentGeneration(for: kind) == save.generation {
            let nextGen = bumpGeneration(for: kind)
            let settled = save.flushNow(nextGen)
            if !settled && currentGeneration(for: kind) == nextGen && pendingSaveTasks[kind] == nil {
                pendingSaveTasks[kind] = PendingSave(task: nil, generation: nextGen, flushNow: save.flushNow)
            }
        }
    }

    func cancelPendingSave(for kind: MetricsDataKind) {
        pendingSaveTasks[kind]?.task?.cancel()
        pendingSaveTasks[kind] = nil
    }

    var pendingSaveCount: Int { pendingSaveTasks.count }

    // MARK: - Retention Pruning (Fail-Closed Checked Variants + Safe Non-Throwing Convenience)

    nonisolated static func historyCutoff(relativeTo now: Date, calendar: Calendar) -> Date? {
        calendar.date(byAdding: .month, value: -12, to: now)
    }

    nonisolated static func pruneHistoryBucketsChecked(
        _ buckets: [HourBucket],
        relativeTo now: Date,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) throws -> [HourBucket] {
        let cutoff = historyCutoff(relativeTo: now, calendar: calendar)
        return try BloodMetricsBridge.filterValidHistoryChecked(buckets, cutoff: cutoff)
    }

    /// Preserves existing buckets unchanged on any Blood bridge failure (never returns `[]` on error, A-S3-01).
    nonisolated static func pruneHistoryBuckets(
        _ buckets: [HourBucket],
        relativeTo now: Date,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> [HourBucket] {
        (try? pruneHistoryBucketsChecked(buckets, relativeTo: now, calendar: calendar)) ?? buckets
    }

    nonisolated static func pruneHistoryFileChecked(
        _ file: HistoryStoreFile,
        relativeTo now: Date,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) throws -> (file: HistoryStoreFile, didChange: Bool) {
        let pruned = try pruneHistoryBucketsChecked(file.buckets, relativeTo: now, calendar: calendar)
        let didChange = pruned != file.buckets
        return (
            HistoryStoreFile(schemaVersion: HistoryStoreFile.currentSchemaVersion, buckets: pruned),
            didChange
        )
    }

    nonisolated static func pruneHistoryFile(
        _ file: HistoryStoreFile,
        relativeTo now: Date,
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> (file: HistoryStoreFile, didChange: Bool) {
        (try? pruneHistoryFileChecked(file, relativeTo: now, calendar: calendar)) ?? (file, false)
    }

    nonisolated static func pruneBatterySegmentsChecked(
        _ segments: [DischargeSegment],
        retentionDays: Int = 30,
        relativeTo now: Date
    ) throws -> [DischargeSegment] {
        try BloodMetricsBridge.pruneBatterySegmentsChecked(segments, retentionDays: retentionDays, now: now)
    }

    /// Preserves existing segments unchanged on any Blood bridge failure (never returns `[]` on error, A-S3-01).
    nonisolated static func pruneBatterySegments(
        _ segments: [DischargeSegment],
        retentionDays: Int = 30,
        relativeTo now: Date
    ) -> [DischargeSegment] {
        (try? pruneBatterySegmentsChecked(segments, retentionDays: retentionDays, relativeTo: now)) ?? segments
    }

    nonisolated static func pruneBatteryReading(_ reading: BatteryReadingRecord?, retentionDays: Int = 30, relativeTo now: Date) -> BatteryReadingRecord? {
        guard let reading, (0...100).contains(reading.percent) else { return nil }
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400.0)
        guard reading.recordedAt >= cutoff else { return nil }
        return reading
    }

    nonisolated static func pruneBatteryFileChecked(
        _ file: BatteryStoreFile,
        retentionDays: Int = 30,
        relativeTo now: Date
    ) throws -> (file: BatteryStoreFile, didChange: Bool) {
        let prunedSegments = try pruneBatterySegmentsChecked(file.segments, retentionDays: retentionDays, relativeTo: now)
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

    nonisolated static func pruneBatteryFile(
        _ file: BatteryStoreFile,
        retentionDays: Int = 30,
        relativeTo now: Date
    ) -> (file: BatteryStoreFile, didChange: Bool) {
        (try? pruneBatteryFileChecked(file, retentionDays: retentionDays, relativeTo: now)) ?? (file, false)
    }
}

// MARK: - Serialized Background Store I/O

/// Thread-safe I/O worker that serializes all disk reads, atomic writes, removals, and retention sweeps
/// on a dedicated utility DispatchQueue while enforcing Stage 3 hardening:
/// - Descriptor-anchored `O_NOFOLLOW`/`openat`/`mkdirat`/`fstat`/`fchmod`/`renameatx_np`/`unlinkat`
///   with established `(st_dev, st_ino)` directory identity verification and enforced private modes.
/// - Atomic exclusive creation (`renameatx_np(RENAME_EXCL)`), atomic swap-and-verify replacement (`renameatx_np(RENAME_SWAP)`),
///   and atomic stage-and-verify removal (`renameatx_np(RENAME_EXCL)`) with automatic rollback on external conflict.
/// - Per-file `TrustedState` digest chain separating integrity failures (protected) from retryable write errors.
/// - Stateless Blood JSON codecs executing directly on this utility queue with zero MainActor hop.
private final class StoreIO: @unchecked Sendable {
    private enum TrustedState: Equatable {
        case absent
        case digest(SHA256.Digest)
    }

    private struct DirectoryIdentity: Equatable, Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private static let maxJSONFileBytes = 32 * 1024 * 1024
    private static let maxSaltFileBytes = 4096

    let baseDirectory: URL
    private let fileManager: FileManager
    private let queue = DispatchQueue(label: "dev.sarzgit.muffle.metrics-store-io", qos: .utility)
    private let generationLock = NSLock()
    private let hookLock = NSLock()
    private var generations: [MetricsDataKind: UInt64] = [:]

    // Test hooks protected by `hookLock`
    private struct CommittedWithStagingConflict: Error {
        let underlying: MetricsStoreError
    }

    private var _beforeCommitHook: (@Sendable (StoreCommitAction) -> Void)?
    private var _beforeTrustAdvanceHook: (@Sendable (StoreCommitAction) -> Void)?
    private var _beforeFinalCleanupUnlinkHook: (@Sendable (URL, String) -> Void)?
    private var _afterFinalCleanupDigestHook: (@Sendable (URL, String) -> Void)?
    private var _beforeSaltPublishVerifyHook: (@Sendable (URL) -> Void)?
    private var _beforeErrorCleanupHook: (@Sendable (URL, String) -> Void)?
    private var _beforeExplicitRemoveHook: (@Sendable (URL) -> Void)?
    private var _beforeRollbackCheckHook: (@Sendable (URL) -> Void)?
    private var _beforeRollbackSwapHook: (@Sendable (URL) -> Void)?
    private var _beforePostRollbackReadHook: (@Sendable (URL) -> Void)?
    private var _beforeRemoveRollbackHook: (@Sendable (URL) -> Void)?
    private var _beforeSyncPersistHook: (@Sendable (URL) -> Void)?
    private var _beforeSweepDeviceBatteryHook: (@Sendable (String) -> Void)?
    private var _onSweepBatteryGenCapturedHook: (@Sendable (String, UInt64) -> Void)?
    private var _beforeRemoveSyncQueueHook: (@Sendable (MetricsDataKind) -> Void)?
    private var _interruptAtStage: StoreInterruptStage?
    private final class ProtectedFileMap: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [URL: MetricsStoreError] = [:]

        subscript(url: URL) -> MetricsStoreError? {
            get { lock.withLock { storage[url] } }
            set { lock.withLock { storage[url] = newValue } }
        }

        var firstError: MetricsStoreError? {
            lock.withLock { storage.values.first }
        }
    }

    private var _failNextWriteError: String?
    private var _failNextChmod = false
    private var _failNextCleanupUnlink = false
    private var _failNextOwnedRename = false
    private var _failNextFsync = false
    private var _afterFinalDisplacedReadHook: (@Sendable (URL) -> Void)?
    private var _afterPreChmodCanonicalVerifyHook: (@Sendable (URL) -> Void)?
    private var _afterRemovalDisplacedVerifyHook: (@Sendable (URL) -> Void)?
    private var _afterFailedPromotionStagedVerifyHook: (@Sendable (URL) -> Void)?
    private var _afterReadDecodeHook: (@Sendable (URL) -> Void)?
    private var _beforeRemovalOwnedRenameHook: (@Sendable (URL) -> Void)?
    private var _beforeSwapResolutionCheckHook: (@Sendable (URL, String) -> Void)?
    private var _failNextDisplacedChmod = false
    private var _failNextConflictRename = false
    private var _failNextCommitSwap = false
    private var _failNextReverseRollbackSwap = false
    private var _failNextInitialStageRename = false
    private var _failNextDirFsync = false
    private var _failNextCreatedInodeCapture = false
    private var _failDirectoryEnumerationAfterFirstEntryHook: (@Sendable (URL) -> Int32?)?
    private var _directoryEntryOrderHook: (@Sendable (URL, [String]) -> [String])?

    // `protectedFiles` uses leaf `ProtectedFileMap` lock so `protectionError(for:)` never blocks on `queue.sync` (N-S3-R5-01).
    private let protectedFiles = ProtectedFileMap()
    // Accessed strictly on `queue`.
    private var trustedState: [URL: TrustedState] = [:]
    private var trustedDirectories: [String: DirectoryIdentity] = [:]
    private var trustedDirectoryPathsByIdentity: [DirectoryIdentity: String] = [:]
    private var rejectedSaltInodes: Set<DirectoryIdentity> = []
    private var observedAbsentSalt = false

    var beforeCommitHook: (@Sendable (StoreCommitAction) -> Void)? {
        get { hookLock.withLock { _beforeCommitHook } }
        set { hookLock.withLock { _beforeCommitHook = newValue } }
    }

    var beforeTrustAdvanceHook: (@Sendable (StoreCommitAction) -> Void)? {
        get { hookLock.withLock { _beforeTrustAdvanceHook } }
        set { hookLock.withLock { _beforeTrustAdvanceHook = newValue } }
    }

    var beforeFinalCleanupUnlinkHook: (@Sendable (URL, String) -> Void)? {
        get { hookLock.withLock { _beforeFinalCleanupUnlinkHook } }
        set { hookLock.withLock { _beforeFinalCleanupUnlinkHook = newValue } }
    }

    var afterFinalCleanupDigestHook: (@Sendable (URL, String) -> Void)? {
        get { hookLock.withLock { _afterFinalCleanupDigestHook } }
        set { hookLock.withLock { _afterFinalCleanupDigestHook = newValue } }
    }

    var beforeSaltPublishVerifyHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeSaltPublishVerifyHook } }
        set { hookLock.withLock { _beforeSaltPublishVerifyHook = newValue } }
    }

    var beforeErrorCleanupHook: (@Sendable (URL, String) -> Void)? {
        get { hookLock.withLock { _beforeErrorCleanupHook } }
        set { hookLock.withLock { _beforeErrorCleanupHook = newValue } }
    }

    var beforeExplicitRemoveHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeExplicitRemoveHook } }
        set { hookLock.withLock { _beforeExplicitRemoveHook = newValue } }
    }

    var beforeRollbackCheckHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeRollbackCheckHook } }
        set { hookLock.withLock { _beforeRollbackCheckHook = newValue } }
    }

    var beforeRollbackSwapHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeRollbackSwapHook } }
        set { hookLock.withLock { _beforeRollbackSwapHook = newValue } }
    }

    var beforePostRollbackReadHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforePostRollbackReadHook } }
        set { hookLock.withLock { _beforePostRollbackReadHook = newValue } }
    }

    var beforeRemoveRollbackHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeRemoveRollbackHook } }
        set { hookLock.withLock { _beforeRemoveRollbackHook = newValue } }
    }

    var beforeSyncPersistHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeSyncPersistHook } }
        set { hookLock.withLock { _beforeSyncPersistHook = newValue } }
    }

    var beforeSweepDeviceBatteryHook: (@Sendable (String) -> Void)? {
        get { hookLock.withLock { _beforeSweepDeviceBatteryHook } }
        set { hookLock.withLock { _beforeSweepDeviceBatteryHook = newValue } }
    }

    var onSweepBatteryGenCapturedHook: (@Sendable (String, UInt64) -> Void)? {
        get { hookLock.withLock { _onSweepBatteryGenCapturedHook } }
        set { hookLock.withLock { _onSweepBatteryGenCapturedHook = newValue } }
    }

    var beforeRemoveSyncQueueHook: (@Sendable (MetricsDataKind) -> Void)? {
        get { hookLock.withLock { _beforeRemoveSyncQueueHook } }
        set { hookLock.withLock { _beforeRemoveSyncQueueHook = newValue } }
    }

    var interruptAtStage: StoreInterruptStage? {
        get { hookLock.withLock { _interruptAtStage } }
        set { hookLock.withLock { _interruptAtStage = newValue } }
    }

    var failNextWriteError: String? {
        get { hookLock.withLock { _failNextWriteError } }
        set { hookLock.withLock { _failNextWriteError = newValue } }
    }

    var failNextChmod: Bool {
        get { hookLock.withLock { _failNextChmod } }
        set { hookLock.withLock { _failNextChmod = newValue } }
    }

    var failNextCleanupUnlink: Bool {
        get { hookLock.withLock { _failNextCleanupUnlink } }
        set { hookLock.withLock { _failNextCleanupUnlink = newValue } }
    }

    var failNextOwnedRename: Bool {
        get { hookLock.withLock { _failNextOwnedRename } }
        set { hookLock.withLock { _failNextOwnedRename = newValue } }
    }

    var failNextFsync: Bool {
        get { hookLock.withLock { _failNextFsync } }
        set { hookLock.withLock { _failNextFsync = newValue } }
    }

    var afterFinalDisplacedReadHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _afterFinalDisplacedReadHook } }
        set { hookLock.withLock { _afterFinalDisplacedReadHook = newValue } }
    }

    var afterPreChmodCanonicalVerifyHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _afterPreChmodCanonicalVerifyHook } }
        set { hookLock.withLock { _afterPreChmodCanonicalVerifyHook = newValue } }
    }

    var afterRemovalDisplacedVerifyHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _afterRemovalDisplacedVerifyHook } }
        set { hookLock.withLock { _afterRemovalDisplacedVerifyHook = newValue } }
    }

    var afterFailedPromotionStagedVerifyHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _afterFailedPromotionStagedVerifyHook } }
        set { hookLock.withLock { _afterFailedPromotionStagedVerifyHook = newValue } }
    }

    var afterReadDecodeHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _afterReadDecodeHook } }
        set { hookLock.withLock { _afterReadDecodeHook = newValue } }
    }

    var beforeRemovalOwnedRenameHook: (@Sendable (URL) -> Void)? {
        get { hookLock.withLock { _beforeRemovalOwnedRenameHook } }
        set { hookLock.withLock { _beforeRemovalOwnedRenameHook = newValue } }
    }

    var beforeSwapResolutionCheckHook: (@Sendable (URL, String) -> Void)? {
        get { hookLock.withLock { _beforeSwapResolutionCheckHook } }
        set { hookLock.withLock { _beforeSwapResolutionCheckHook = newValue } }
    }

    var failNextDisplacedChmod: Bool {
        get { hookLock.withLock { _failNextDisplacedChmod } }
        set { hookLock.withLock { _failNextDisplacedChmod = newValue } }
    }

    var failNextConflictRename: Bool {
        get { hookLock.withLock { _failNextConflictRename } }
        set { hookLock.withLock { _failNextConflictRename = newValue } }
    }

    var failNextCommitSwap: Bool {
        get { hookLock.withLock { _failNextCommitSwap } }
        set { hookLock.withLock { _failNextCommitSwap = newValue } }
    }

    var failNextReverseRollbackSwap: Bool {
        get { hookLock.withLock { _failNextReverseRollbackSwap } }
        set { hookLock.withLock { _failNextReverseRollbackSwap = newValue } }
    }

    var failNextInitialStageRename: Bool {
        get { hookLock.withLock { _failNextInitialStageRename } }
        set { hookLock.withLock { _failNextInitialStageRename = newValue } }
    }

    var failNextDirFsync: Bool {
        get { hookLock.withLock { _failNextDirFsync } }
        set { hookLock.withLock { _failNextDirFsync = newValue } }
    }

    var failNextCreatedInodeCapture: Bool {
        get { hookLock.withLock { _failNextCreatedInodeCapture } }
        set { hookLock.withLock { _failNextCreatedInodeCapture = newValue } }
    }

    var failDirectoryEnumerationAfterFirstEntryHook: (@Sendable (URL) -> Int32?)? {
        get { hookLock.withLock { _failDirectoryEnumerationAfterFirstEntryHook } }
        set { hookLock.withLock { _failDirectoryEnumerationAfterFirstEntryHook = newValue } }
    }

    var directoryEntryOrderHook: (@Sendable (URL, [String]) -> [String])? {
        get { hookLock.withLock { _directoryEntryOrderHook } }
        set { hookLock.withLock { _directoryEntryOrderHook = newValue } }
    }

    private func consumeWriteErrorHook() -> String? {
        hookLock.withLock {
            let err = _failNextWriteError
            _failNextWriteError = nil
            return err
        }
    }

    private func consumeChmodFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextChmod
            _failNextChmod = false
            return fail
        }
    }

    private func consumeCleanupUnlinkFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextCleanupUnlink
            _failNextCleanupUnlink = false
            return fail
        }
    }

    private func consumeOwnedRenameFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextOwnedRename
            _failNextOwnedRename = false
            return fail
        }
    }

    private func consumeFsyncFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextFsync
            _failNextFsync = false
            return fail
        }
    }

    private func consumeDisplacedChmodFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextDisplacedChmod
            _failNextDisplacedChmod = false
            return fail
        }
    }

    private func consumeConflictRenameFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextConflictRename
            _failNextConflictRename = false
            return fail
        }
    }

    private func consumeCommitSwapFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextCommitSwap
            _failNextCommitSwap = false
            return fail
        }
    }

    private func consumeReverseRollbackSwapFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextReverseRollbackSwap
            _failNextReverseRollbackSwap = false
            return fail
        }
    }

    private func consumeInitialStageRenameFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextInitialStageRename
            _failNextInitialStageRename = false
            return fail
        }
    }

    private func consumeDirFsyncFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextDirFsync
            _failNextDirFsync = false
            return fail
        }
    }

    private func consumeCreatedInodeCaptureFailureHook() -> Bool {
        hookLock.withLock {
            let fail = _failNextCreatedInodeCapture
            _failNextCreatedInodeCapture = false
            return fail
        }
    }

    /// Captures the exact `(st_dev, st_ino)` creation identity of a newly opened regular staging
    /// file descriptor; fails closed if `fstat` fails or the descriptor is not a regular file (A-S3-71).
    private func captureCreatedFileIdentity(_ fd: Int32) -> DirectoryIdentity? {
        if consumeCreatedInodeCaptureFailureHook() { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DirectoryIdentity(dev: st.st_dev, ino: st.st_ino)
    }

    private enum HeldDisplacedCheckResult {
        case intact(stat)
        case modifiedContent(Data)
        case identityOrMetadataChanged
    }

    /// Re-verifies a held displaced/staged file descriptor against `expectedIno`, `expectedDigest`,
    /// current directory entry `name`, exclusive ownership (`st_nlink == 1`), and pre/post content +
    /// metadata stability immediately before permission tightening and trust advancement (A-S3-67, A-S3-69).
    private func verifyHeldDisplacedForCommit(
        dirFD: Int32,
        name: String,
        fd: Int32,
        expectedIno: ino_t,
        expectedDigest: SHA256.Digest,
        initialStat: stat,
        maxBytes: Int
    ) -> HeldDisplacedCheckResult {
        var preFD = stat()
        var preEntry = stat()
        guard fstat(fd, &preFD) == 0,
              fstatat(dirFD, name, &preEntry, AT_SYMLINK_NOFOLLOW) == 0,
              preFD.st_dev == preEntry.st_dev,
              preFD.st_ino == preEntry.st_ino,
              preFD.st_dev == initialStat.st_dev,
              preFD.st_ino == expectedIno,
              (preFD.st_mode & S_IFMT) == S_IFREG,
              preFD.st_uid == geteuid(),
              preFD.st_nlink == 1,
              preFD.st_size >= 0,
              preFD.st_size <= Int64(maxBytes) else {
            return .identityOrMetadataChanged
        }
        guard let currentBytes = readAllFromFD(fd, maxBytes: maxBytes) else {
            return .identityOrMetadataChanged
        }
        guard SHA256.hash(data: currentBytes) == expectedDigest else {
            return .modifiedContent(currentBytes)
        }
        var postFD = stat()
        var postEntry = stat()
        guard fstat(fd, &postFD) == 0,
              fstatat(dirFD, name, &postEntry, AT_SYMLINK_NOFOLLOW) == 0,
              postFD.st_dev == preFD.st_dev,
              postFD.st_ino == preFD.st_ino,
              postEntry.st_dev == preFD.st_dev,
              postEntry.st_ino == preFD.st_ino,
              postFD.st_ino == expectedIno,
              (postFD.st_mode & S_IFMT) == S_IFREG,
              postFD.st_uid == geteuid(),
              postFD.st_nlink == 1,
              postFD.st_mode == preFD.st_mode,
              postFD.st_size == Int64(currentBytes.count),
              Self.sameTimespec(preFD.st_mtimespec, initialStat.st_mtimespec),
              Self.sameTimespec(preFD.st_ctimespec, initialStat.st_ctimespec),
              Self.sameTimespec(postFD.st_mtimespec, preFD.st_mtimespec),
              Self.sameTimespec(postFD.st_ctimespec, preFD.st_ctimespec) else {
            return .identityOrMetadataChanged
        }
        return .intact(postFD)
    }

    /// Cheap zero-hash check verifying directory identity and that live canonical `fileName`
    /// still binds the exact previously verified `(st_dev, st_ino)`, regular private single-link
    /// ownership, mode, size, `st_mtimespec`, and `st_ctimespec` (A-S3-74).
    private func verifyCanonicalStatUnchangedFast(
        dirFD: Int32,
        fileName: String,
        expectedStat: stat,
        requirePrivateMode: Bool,
        requireSingleLink: Bool,
        dirValidationURL: URL,
        label: String
    ) -> Bool {
        guard (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)) != nil else {
            return false
        }
        var cur = stat()
        guard fstatat(dirFD, fileName, &cur, AT_SYMLINK_NOFOLLOW) == 0,
              cur.st_dev == expectedStat.st_dev,
              cur.st_ino == expectedStat.st_ino,
              (cur.st_mode & S_IFMT) == S_IFREG,
              cur.st_uid == geteuid(),
              (!requirePrivateMode || (cur.st_mode & 0o077) == 0),
              (!requireSingleLink || cur.st_nlink == 1),
              cur.st_nlink == expectedStat.st_nlink,
              cur.st_mode == expectedStat.st_mode,
              cur.st_size == expectedStat.st_size,
              Self.sameTimespec(cur.st_mtimespec, expectedStat.st_mtimespec),
              Self.sameTimespec(cur.st_ctimespec, expectedStat.st_ctimespec) else {
            return false
        }
        return true
    }

    /// Cheap zero-hash check verifying that held displaced/staged `fd` and directory entry `name`
    /// still bind `expectedIno` and unchanged `expectedStat` metadata (regular file, owner,
    /// `st_nlink == 1`, mode, size, `st_mtimespec`, `st_ctimespec`, optional private mode) (A-S3-74).
    private func verifyHeldDisplacedStatUnchangedFast(
        dirFD: Int32,
        name: String,
        fd: Int32,
        expectedIno: ino_t,
        expectedStat: stat,
        requirePrivateMode: Bool = false
    ) -> Bool {
        var curFD = stat()
        var curEntry = stat()
        guard fstat(fd, &curFD) == 0,
              fstatat(dirFD, name, &curEntry, AT_SYMLINK_NOFOLLOW) == 0,
              curFD.st_dev == expectedStat.st_dev,
              curFD.st_ino == expectedIno,
              curEntry.st_dev == expectedStat.st_dev,
              curEntry.st_ino == expectedIno,
              (curFD.st_mode & S_IFMT) == S_IFREG,
              curFD.st_uid == geteuid(),
              curFD.st_nlink == 1,
              (!requirePrivateMode || (curFD.st_mode & 0o077) == 0),
              curFD.st_mode == expectedStat.st_mode,
              curFD.st_size == expectedStat.st_size,
              Self.sameTimespec(curFD.st_mtimespec, expectedStat.st_mtimespec),
              Self.sameTimespec(curFD.st_ctimespec, expectedStat.st_ctimespec) else {
            return false
        }
        return true
    }

    private func performDirFsync(_ dirFD: Int32) -> String? {
        if consumeDirFsyncFailureHook() {
            return "simulated directory fsync failure"
        }
        guard fsync(dirFD) == 0 else {
            return String(cString: strerror(errno))
        }
        return nil
    }

    func protectionError(for url: URL?) -> MetricsStoreError? {
        if let url { return protectedFiles[url] }
        return protectedFiles.firstError
    }

    init(baseDirectory: URL, fileManager: FileManager) {
        self.baseDirectory = URL(fileURLWithPath: baseDirectory.standardizedFileURL.path, isDirectory: true)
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

    // MARK: - Descriptor-Anchored POSIX Helpers (O_NOFOLLOW / openat / fstat / Identity)

    private static func isSafeComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private func performFchmod(_ fd: Int32, mode: mode_t, label: String) throws {
        if consumeChmodFailureHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: "failed to set private permissions")
        }
        guard fchmod(fd, mode) == 0 else {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
    }

    private func performDisplacedFchmod(_ fd: Int32, mode: mode_t, label: String) throws {
        if consumeDisplacedChmodFailureHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: "failed to tighten displaced file permissions")
        }
        guard fchmod(fd, mode) == 0 else {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
    }

    /// Renames a conflicting staging file to `.conflict.stage.tmp` via `RENAME_EXCL` and returns an error
    /// message on failure instead of silently discarding the rename status (A-S3-42).
    private func performConflictRename(dirFD: Int32, from: String, to: String) -> String? {
        if consumeConflictRenameFailureHook() {
            return "failed to seal conflict file"
        }
        if renameatx_np(dirFD, from, dirFD, to, UInt32(RENAME_EXCL)) != 0 {
            return String(cString: strerror(errno))
        }
        return nil
    }

    private static func enrichConflictSealError(_ err: MetricsStoreError, sealFailure: String?, label: String) -> MetricsStoreError {
        guard let sealFailure else { return err }
        return .unreadableFile(
            file: label,
            reason: "\(err.localizedDescription) (conflict seal failed: \(sealFailure); staging file left intact)"
        )
    }

    private struct RequiredCanonicalSpec {
        let fileName: String
        let expectedHex: String
        let requireValid: Bool
        let requirePrivateMode: Bool
        let requireSingleLink: Bool
        var expectedIno: ino_t? = nil
        var disallowedIno: ino_t? = nil
    }

    private struct CleanupOutcome {
        let integrityError: MetricsStoreError?
        let warning: String?
    }

    private struct SwapResolutionOutcome {
        let primaryError: MetricsStoreError?
        let hasRetryableUnresolved: Bool
    }

    private struct RollbackOutcome {
        let restored: Bool
        let sealFailure: String?
        let cleanupError: MetricsStoreError?
        let cleanupWarning: String?
    }

    private static func appendWarning(_ base: MetricsStoreError, prefix: String, warning: String?, label: String) -> MetricsStoreError {
        guard let warning else { return base }
        let reason = "\(base.localizedDescription) (\(prefix): \(warning))"
        return base.isIntegrityFailure
            ? .unreadableFile(file: label, reason: reason)
            : .writeFailed(file: label, reason: reason)
    }

    private static func mergeCleanupOutcome(
        _ base: MetricsStoreError,
        outcome: CleanupOutcome,
        sealFailure: String? = nil,
        label: String
    ) -> MetricsStoreError {
        var combined = enrichConflictSealError(base, sealFailure: sealFailure, label: label)
        if let integrityError = outcome.integrityError {
            combined = .unreadableFile(
                file: label,
                reason: "\(combined.localizedDescription); staging cleanup error: \(integrityError.localizedDescription)"
            )
        }
        return appendWarning(combined, prefix: "staging cleanup warning", warning: outcome.warning, label: label)
    }

    private static func mergeRollbackError(
        _ base: MetricsStoreError,
        rollback: RollbackOutcome,
        label: String
    ) -> MetricsStoreError {
        let combined = mergeCleanupOutcome(
            base,
            outcome: CleanupOutcome(integrityError: rollback.cleanupError, warning: nil),
            sealFailure: rollback.sealFailure,
            label: label
        )
        return appendWarning(combined, prefix: "rollback cleanup warning", warning: rollback.cleanupWarning, label: label)
    }

    /// Returns the kernel-verified live path of an open directory descriptor via `F_GETPATH` (Darwin),
    /// reflecting exact on-disk casing even after a case-only rename on case-insensitive APFS (A-S3-34).
    private static func liveDirectoryPath(forFD fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        let fullPath = buf.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        return fullPath.isEmpty ? nil : fullPath
    }

    private static func liveDirectoryBasename(forFD fd: Int32) -> String? {
        guard let fullPath = liveDirectoryPath(forFD: fd) else { return nil }
        return URL(fileURLWithPath: fullPath).lastPathComponent
    }

    /// Returns the sibling device ID if `fd` currently resides directly inside `devices/`,
    /// preventing an unrelated directory name outside `devices/` from being marked protected (A-S3-34).
    private func liveDeviceSiblingID(forFD fd: Int32) -> String? {
        guard let fullPath = Self.liveDirectoryPath(forFD: fd) else { return nil }
        let liveURL = URL(fileURLWithPath: fullPath).standardizedFileURL
        let liveParent = liveURL.deletingLastPathComponent().standardizedFileURL.path
        let resolvedDevices = devicesRootURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard liveParent == devicesRootURL.standardizedFileURL.path || liveParent == resolvedDevices else {
            return nil
        }
        let name = liveURL.lastPathComponent
        return Self.isSafeComponent(name) ? name : nil
    }

    /// Enumerates all entry names in `dirFD`, clearing `errno` before every `readdir` call so errors
    /// are distinguished from end-of-directory and surfaced as retryable `.writeFailed` (A-S3-39).
    private func readDirectoryEntries(in dirFD: Int32, dirURL: URL, label: String) throws -> [String] {
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let dirStream = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
        defer { closedir(dirStream) }
        rewinddir(dirStream)

        var names: [String] = []
        var nonDotCount = 0
        while true {
            errno = 0
            guard let entry = readdir(dirStream) else {
                let err = errno
                if err != 0 {
                    throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(err)))
                }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            names.append(name)
            if name != "." && name != ".." {
                nonDotCount += 1
                if nonDotCount == 1, let injectedErrno = failDirectoryEnumerationAfterFirstEntryHook?(dirURL) {
                    throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(injectedErrno)))
                }
            }
        }
        if let reorder = directoryEntryOrderHook {
            return reorder(dirURL, names)
        }
        return names
    }

    private static func digestHex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func isLowercaseSHA256Hex(_ s: String) -> Bool {
        guard s.count == 64 else { return false }
        return s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    private enum ParsedOwnedStagingName {
        case createWrite(txID: String, digestHex: String, createdIno: ino_t?)
        case owned(txID: String, digestHex: String, stagingIno: ino_t?)
        case legacyWrite(txID: String, digestHex: String)
        case replaceWrite(txID: String, expectedHex: String, newHex: String, origIno: ino_t?, createdIno: ino_t?)
        case rollback(txID: String, restoredHex: String, uncommittedHex: String, restoredIno: ino_t?, createdIno: ino_t?)
        case remove(txID: String, expectedHex: String, origIno: ino_t?)
        case swap(txID: String, expectedHex: String, newHex: String, origIno: ino_t?, createdIno: ino_t?)

        var txID: String {
            switch self {
            case .createWrite(let txID, _, _),
                 .owned(let txID, _, _),
                 .legacyWrite(let txID, _),
                 .replaceWrite(let txID, _, _, _, _),
                 .rollback(let txID, _, _, _, _),
                 .remove(let txID, _, _),
                 .swap(let txID, _, _, _, _):
                return txID
            }
        }
    }

    /// Parses ONLY exact Muffle content-addressed staging filenames (A-S3-19, A-S3-20, A-S3-42, A-S3-55, A-S3-57, A-S3-65, A-S3-71, A-S3-77):
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX>[.s<INO>].create.write.tmp` (fresh JSON creation; also `.salt.key.<UUID>.<64-HEX>[.s<INO>].write.tmp`)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX>[.s<INO>].owned.tmp` (explicit-clear promoted residue)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX>.write.tmp` (ambiguous legacy JSON staging; requires matching canonical survival)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX-EXPECTED>.<64-HEX-NEW>[.i<ORIG>][.s<CREATED>].write.tmp` (pre-commit replacement)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX-RESTORED>.<64-HEX-UNCOMMITTED>[.i<RESTORED>][.s<CREATED>].rollback.tmp` (verified rollback residue)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX>[.i<ORIG>].remove[.owned].tmp` (automatic removal; requires canonical absence)
    /// - `.<fileName>.<CANONICAL-UPPERCASE-UUID>.<64-HEX-EXPECTED>.<64-HEX-NEW>[.i<ORIG>][.s<CREATED>].swap.tmp` (active swap)
    /// Pre-fsync partial files and ambiguous conflict files (`.stage.tmp`) are never matched.
    private static func parseOwnedStagingName(_ name: String, forFileName fileName: String) -> ParsedOwnedStagingName? {
        let prefix = ".\(fileName)."
        guard name.hasPrefix(prefix) else { return nil }
        func splitMiddle(suffix: String) -> [Substring]? {
            guard name.hasSuffix(suffix) else { return nil }
            let start = name.index(name.startIndex, offsetBy: prefix.count)
            let end = name.index(name.endIndex, offsetBy: -suffix.count)
            guard start < end else { return nil }
            return name[start..<end].split(separator: ".", omittingEmptySubsequences: false)
        }
        func validUUID(_ part: Substring) -> String? {
            let txID = String(part)
            guard let parsedUUID = UUID(uuidString: txID), parsedUUID.uuidString == txID else { return nil }
            return txID
        }
        func parsePrefixedIno(_ part: Substring, prefix ch: Character) -> ino_t? {
            let s = String(part)
            guard s.first == ch, let val = ino_t(s.dropFirst()), "\(ch)\(val)" == s else { return nil }
            return val
        }

        // Check `.remove.owned.tmp` BEFORE `.owned.tmp` so promoted automatic-removal residue NEVER loses
        // its canonical-absence requirement during recovery (A-S3-77).
        if let parts = splitMiddle(suffix: ".remove.owned.tmp"),
           let first = parts.first, let txID = validUUID(first) {
            if parts.count == 3, isLowercaseSHA256Hex(String(parts[1])),
               let origIno = parsePrefixedIno(parts[2], prefix: "i") {
                return .remove(txID: txID, expectedHex: String(parts[1]), origIno: origIno)
            }
            return nil
        }
        if let parts = splitMiddle(suffix: ".owned.tmp"),
           let first = parts.first, let txID = validUUID(first) {
            if parts.count == 2 {
                let hex = String(parts[1])
                guard isLowercaseSHA256Hex(hex) else { return nil }
                return .owned(txID: txID, digestHex: hex, stagingIno: nil)
            }
            if parts.count == 3 {
                let hex = String(parts[1])
                guard isLowercaseSHA256Hex(hex),
                      let stagingIno = parsePrefixedIno(parts[2], prefix: "s") else { return nil }
                return .owned(txID: txID, digestHex: hex, stagingIno: stagingIno)
            }
            return nil
        }
        if let parts = splitMiddle(suffix: ".remove.tmp"),
           let first = parts.first, let txID = validUUID(first) {
            if parts.count == 2 {
                let hex = String(parts[1])
                guard isLowercaseSHA256Hex(hex) else { return nil }
                return .remove(txID: txID, expectedHex: hex, origIno: nil)
            }
            if parts.count == 3 {
                let hex = String(parts[1])
                guard isLowercaseSHA256Hex(hex), let origIno = parsePrefixedIno(parts[2], prefix: "i") else { return nil }
                return .remove(txID: txID, expectedHex: hex, origIno: origIno)
            }
            return nil
        }
        if let parts = splitMiddle(suffix: ".write.tmp") {
            guard let first = parts.first, let txID = validUUID(first) else { return nil }
            if parts.count == 2 {
                let hex = String(parts[1])
                guard isLowercaseSHA256Hex(hex) else { return nil }
                return fileName == "salt.key"
                    ? .createWrite(txID: txID, digestHex: hex, createdIno: nil)
                    : .legacyWrite(txID: txID, digestHex: hex)
            }
            if parts.count == 3 {
                let p1 = String(parts[1])
                let p2 = String(parts[2])
                if p2 == "create", isLowercaseSHA256Hex(p1) {
                    return .createWrite(txID: txID, digestHex: p1, createdIno: nil)
                }
                if fileName == "salt.key", isLowercaseSHA256Hex(p1),
                   let createdIno = parsePrefixedIno(parts[2], prefix: "s") {
                    return .createWrite(txID: txID, digestHex: p1, createdIno: createdIno)
                }
                if isLowercaseSHA256Hex(p1), isLowercaseSHA256Hex(p2) {
                    return .replaceWrite(txID: txID, expectedHex: p1, newHex: p2, origIno: nil, createdIno: nil)
                }
            }
            if parts.count == 4 {
                let p1 = String(parts[1])
                if String(parts[3]) == "create", isLowercaseSHA256Hex(p1),
                   let createdIno = parsePrefixedIno(parts[2], prefix: "s") {
                    return .createWrite(txID: txID, digestHex: p1, createdIno: createdIno)
                }
                let p2 = String(parts[2])
                if isLowercaseSHA256Hex(p1), isLowercaseSHA256Hex(p2),
                   let origIno = parsePrefixedIno(parts[3], prefix: "i") {
                    return .replaceWrite(txID: txID, expectedHex: p1, newHex: p2, origIno: origIno, createdIno: nil)
                }
            }
            if parts.count == 5 {
                let p1 = String(parts[1])
                let p2 = String(parts[2])
                guard isLowercaseSHA256Hex(p1), isLowercaseSHA256Hex(p2),
                      let origIno = parsePrefixedIno(parts[3], prefix: "i"),
                      let createdIno = parsePrefixedIno(parts[4], prefix: "s") else { return nil }
                return .replaceWrite(txID: txID, expectedHex: p1, newHex: p2, origIno: origIno, createdIno: createdIno)
            }
            return nil
        }
        if let parts = splitMiddle(suffix: ".swap.tmp"),
           let first = parts.first, let txID = validUUID(first) {
            if parts.count == 3 {
                let expectedHex = String(parts[1])
                let newHex = String(parts[2])
                guard isLowercaseSHA256Hex(expectedHex), isLowercaseSHA256Hex(newHex) else { return nil }
                return .swap(txID: txID, expectedHex: expectedHex, newHex: newHex, origIno: nil, createdIno: nil)
            }
            if parts.count == 4 {
                let expectedHex = String(parts[1])
                let newHex = String(parts[2])
                guard isLowercaseSHA256Hex(expectedHex), isLowercaseSHA256Hex(newHex),
                      let origIno = parsePrefixedIno(parts[3], prefix: "i") else { return nil }
                return .swap(txID: txID, expectedHex: expectedHex, newHex: newHex, origIno: origIno, createdIno: nil)
            }
            if parts.count == 5 {
                let expectedHex = String(parts[1])
                let newHex = String(parts[2])
                guard isLowercaseSHA256Hex(expectedHex), isLowercaseSHA256Hex(newHex),
                      let origIno = parsePrefixedIno(parts[3], prefix: "i"),
                      let createdIno = parsePrefixedIno(parts[4], prefix: "s") else { return nil }
                return .swap(txID: txID, expectedHex: expectedHex, newHex: newHex, origIno: origIno, createdIno: createdIno)
            }
            return nil
        }
        if let parts = splitMiddle(suffix: ".rollback.tmp"),
           let first = parts.first, let txID = validUUID(first) {
            if parts.count == 3 {
                let restoredHex = String(parts[1])
                let uncommittedHex = String(parts[2])
                guard isLowercaseSHA256Hex(restoredHex), isLowercaseSHA256Hex(uncommittedHex) else { return nil }
                return .rollback(txID: txID, restoredHex: restoredHex, uncommittedHex: uncommittedHex, restoredIno: nil, createdIno: nil)
            }
            if parts.count == 4 {
                let restoredHex = String(parts[1])
                let uncommittedHex = String(parts[2])
                guard isLowercaseSHA256Hex(restoredHex), isLowercaseSHA256Hex(uncommittedHex),
                      let restoredIno = parsePrefixedIno(parts[3], prefix: "i") else { return nil }
                return .rollback(txID: txID, restoredHex: restoredHex, uncommittedHex: uncommittedHex, restoredIno: restoredIno, createdIno: nil)
            }
            if parts.count == 5 {
                let restoredHex = String(parts[1])
                let uncommittedHex = String(parts[2])
                guard isLowercaseSHA256Hex(restoredHex), isLowercaseSHA256Hex(uncommittedHex),
                      let restoredIno = parsePrefixedIno(parts[3], prefix: "i"),
                      let createdIno = parsePrefixedIno(parts[4], prefix: "s") else { return nil }
                return .rollback(txID: txID, restoredHex: restoredHex, uncommittedHex: uncommittedHex, restoredIno: restoredIno, createdIno: createdIno)
            }
            return nil
        }
        return nil
    }

    private func performOwnedRename(dirFD: Int32, from stageName: String, to ownedName: String, label: String) throws {
        if consumeOwnedRenameFailureHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: "failed to finalize staging file")
        }
        guard renameatx_np(dirFD, stageName, dirFD, ownedName, UInt32(RENAME_EXCL)) == 0 else {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
    }

    /// Unlinks a demonstrably owned staging file and surfaces any unlink failure as `.writeFailed` (A-S3-20).
    private func performCleanupUnlink(dirFD: Int32, name: String, label: String) throws {
        if consumeCleanupUnlinkFailureHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: "failed to remove temporary staging file")
        }
        if unlinkat(dirFD, name, 0) != 0 && errno != ENOENT {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
    }

    /// Rewinds and reads the complete contents of an open regular-file descriptor up to `maxBytes`.
    /// Returns `nil` on seek, read, or oversize failure without closing `fd`.
    private func readAllFromFD(_ fd: Int32, maxBytes: Int) -> Data? {
        guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 0, st.st_size <= Int64(maxBytes) else { return nil }
        var data = Data()
        if st.st_size > 0 { data.reserveCapacity(Int(st.st_size)) }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let ptr = buf.baseAddress else { return 0 }
                return read(fd, ptr, buf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if data.count + n > maxBytes { return nil }
            data.append(chunk, count: n)
        }
        return data
    }

    /// Opens a regular file via `O_NOFOLLOW | O_NONBLOCK`, validates metadata, reads all bytes,
    /// and returns the still-open file descriptor (caller MUST close it), read bytes, and captured `stat`.
    /// Returns `nil` only on `ENOENT`.
    private func openRegularFileHeldFD(
        dirFD: Int32,
        name: String,
        label: String,
        maxBytes: Int
    ) throws -> (fd: Int32, data: Data, statInfo: stat)? {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw MetricsStoreError.unreadableFile(file: label, reason: "not a regular file")
        }
        guard st.st_uid == geteuid() else {
            close(fd)
            throw MetricsStoreError.unreadableFile(file: label, reason: "file owner mismatch")
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            close(fd)
            throw MetricsStoreError.unreadableFile(file: label, reason: "file size out of bounds")
        }
        guard let data = readAllFromFD(fd, maxBytes: maxBytes) else {
            close(fd)
            throw MetricsStoreError.unreadableFile(file: label, reason: "file could not be read cleanly")
        }
        return (fd, data, st)
    }

    private static func sameTimespec(_ lhs: timespec, _ rhs: timespec) -> Bool {
        lhs.tv_sec == rhs.tv_sec && lhs.tv_nsec == rhs.tv_nsec
    }

    private static func validateCanonicalFileDecoding(_ data: Data, forFileName fileName: String) throws {
        switch fileName {
        case "history.json":
            _ = try BloodMetricsBridge.decodeHistoryJSON(
                data, label: "history.json", supportedVersion: HistoryStoreFile.currentSchemaVersion
            )
        case "battery.json":
            _ = try BloodMetricsBridge.decodeBatteryJSON(
                data, label: "battery.json", supportedVersion: BatteryStoreFile.currentSchemaVersion
            )
        case "index.json":
            _ = try BloodMetricsBridge.decodeIndexJSON(
                data, label: "index.json", supportedVersion: MetricsIndexFile.currentSchemaVersion
            )
        case "salt.key":
            guard data.count >= 32 else {
                throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "key truncated")
            }
        default:
            throw MetricsStoreError.unreadableFile(file: fileName, reason: "unknown data type")
        }
    }

    private enum CanonicalVerificationResult {
        case valid(stat)
        case missingOrChanged
        case decoderFailed(MetricsStoreError)

        var isValid: Bool {
            if case .valid = self { return true }
            return false
        }
    }

    /// Holds the canonical file descriptor open across reading, SHA-256 hashing, and optional schema
    /// decoding, then revalidates the directory chain and canonical fd-to-name binding/metadata before
    /// closing so canonical survival cannot lapse during hashing/decoding (A-S3-20, A-S3-38, A-S3-44).
    /// Distinguishes `.missingOrChanged` (directory/fd/missing/digest/metadata failure) from
    /// `.decoderFailed` (exact SHA-256 matched `expectedHex`, but decoder failed transiently).
    private func verifyCanonicalHeld(
        dirFD: Int32,
        fileName: String,
        expectedHex: String,
        requireValid: Bool,
        requirePrivateMode: Bool = false,
        requireSingleLink: Bool = true,
        expectedIno: ino_t? = nil,
        disallowedIno: ino_t? = nil,
        revalidateDir: Bool = true,
        dirValidationURL: URL,
        label: String,
        maxBytes: Int
    ) -> CanonicalVerificationResult {
        if revalidateDir {
            guard (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)) != nil else {
                return .missingOrChanged
            }
        }
        let canonFD = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard canonFD >= 0 else { return .missingOrChanged }
        defer { close(canonFD) }

        var preFDStat = stat()
        var preEntryStat = stat()
        guard fstat(canonFD, &preFDStat) == 0,
              fstatat(dirFD, fileName, &preEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
              preFDStat.st_dev == preEntryStat.st_dev,
              preFDStat.st_ino == preEntryStat.st_ino,
              (expectedIno == nil || preFDStat.st_ino == expectedIno),
              (disallowedIno == nil || preFDStat.st_ino != disallowedIno),
              (preFDStat.st_mode & S_IFMT) == S_IFREG,
              preFDStat.st_uid == geteuid(),
              (!requirePrivateMode || (preFDStat.st_mode & 0o077) == 0),
              (!requireSingleLink || preFDStat.st_nlink == 1),
              preFDStat.st_size >= 0,
              preFDStat.st_size <= Int64(maxBytes) else {
            return .missingOrChanged
        }

        guard let liveBytes = readAllFromFD(canonFD, maxBytes: maxBytes) else { return .missingOrChanged }
        guard Self.digestHex(SHA256.hash(data: liveBytes)) == expectedHex else { return .missingOrChanged }

        // Capture any decoder failure BEFORE final directory, descriptor, entry, and metadata checks
        // so `.missingOrChanged` always takes precedence over either decoder outcome (A-S3-38, N-S3-R13-02).
        var decodeFailure: MetricsStoreError? = nil
        if requireValid {
            do {
                try Self.validateCanonicalFileDecoding(liveBytes, forFileName: fileName)
            } catch let decodeErr as MetricsStoreError {
                decodeFailure = decodeErr
            } catch {
                decodeFailure = .unreadableFile(file: label, reason: error.localizedDescription)
            }
        }

        if revalidateDir {
            guard (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)) != nil else {
                return .missingOrChanged
            }
        }
        var postFDStat = stat()
        var postEntryStat = stat()
        guard fstat(canonFD, &postFDStat) == 0,
              fstatat(dirFD, fileName, &postEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
              postFDStat.st_dev == preFDStat.st_dev,
              postFDStat.st_ino == preFDStat.st_ino,
              postEntryStat.st_dev == preFDStat.st_dev,
              postEntryStat.st_ino == preFDStat.st_ino,
              (expectedIno == nil || postFDStat.st_ino == expectedIno),
              (disallowedIno == nil || postFDStat.st_ino != disallowedIno),
              (postFDStat.st_mode & S_IFMT) == S_IFREG,
              postFDStat.st_uid == geteuid(),
              (!requirePrivateMode || (postFDStat.st_mode & 0o077) == 0),
              (!requireSingleLink || postFDStat.st_nlink == 1),
              postFDStat.st_size == Int64(liveBytes.count),
              Self.sameTimespec(postFDStat.st_mtimespec, preFDStat.st_mtimespec),
              Self.sameTimespec(postFDStat.st_ctimespec, preFDStat.st_ctimespec) else {
            return .missingOrChanged
        }

        if let decodeFailure {
            return .decoderFailed(decodeFailure)
        }
        return .valid(postFDStat)
    }

    /// Durably seals an owned regular staging file out of automatic cleanup eligibility as
    /// `.conflict.stage.tmp` after revalidating directory identity and exact `(st_dev, st_ino)` binding,
    /// verifying post-rename identity and directory synchronization, and returning any failure explicitly
    /// (A-S3-71).
    private func sealStagingEntryToConflict(
        dirFD: Int32,
        name: String,
        expectedObservedStat: stat,
        fileName: String,
        txID: String,
        dirValidationURL: URL,
        revalidateDir: Bool,
        label: String
    ) -> String? {
        if revalidateDir {
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
            } catch let error as MetricsStoreError {
                return "directory chain invalid before conflict seal (\(error.localizedDescription))"
            } catch {
                return "directory chain invalid before conflict seal (\(error.localizedDescription))"
            }
        }
        var curStat = stat()
        guard fstatat(dirFD, name, &curStat, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT
                ? "staging entry disappeared before conflict seal"
                : "failed to stat staging entry before conflict seal (\(String(cString: strerror(errno))))"
        }
        guard curStat.st_dev == expectedObservedStat.st_dev,
              curStat.st_ino == expectedObservedStat.st_ino,
              (curStat.st_mode & S_IFMT) == S_IFREG,
              curStat.st_uid == geteuid() else {
            return "staging entry identity or ownership changed before conflict seal"
        }
        let conflictName = ".\(fileName).\(txID).conflict.stage.tmp"
        if let renameErr = performConflictRename(dirFD: dirFD, from: name, to: conflictName) {
            return renameErr
        }
        var postStat = stat()
        guard fstatat(dirFD, conflictName, &postStat, AT_SYMLINK_NOFOLLOW) == 0,
              postStat.st_dev == expectedObservedStat.st_dev,
              postStat.st_ino == expectedObservedStat.st_ino else {
            return "conflict seal post-rename identity mismatch"
        }
        if let syncErr = performDirFsync(dirFD) {
            return "directory sync after conflict seal failed (\(syncErr))"
        }
        return nil
    }

    /// Verifies a prepared `.write.tmp` staging file holds private `0600` mode, `st_nlink == 1`, exact owner,
    /// regular file type, exact expected SHA-256, and stable pre/post metadata BEFORE publishing to the
    /// canonical path so non-private, hard-linked, or mutated staging files are never published (A-S3-48, A-S3-54, N-S3-R15-01, A-S3-71).
    private func verifyPreparedStagingBeforePublish(
        dirFD: Int32,
        name: String,
        expectedDigest: SHA256.Digest,
        expectedIno: ino_t? = nil,
        fileName: String,
        txID: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String,
        maxBytes: Int,
        recordRejectedSaltInode: Bool = false
    ) throws {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "prepared staging file became missing, non-regular, or symlinked before publish; existing state was preserved"
            )
            if let protectionURL { protectedFiles[protectionURL] = err }
            throw err
        }
        defer { close(fd) }
        var preFD = stat()
        var preEntry = stat()
        let preStatOK = fstat(fd, &preFD) == 0
        let preEntryOK = fstatat(dirFD, name, &preEntry, AT_SYMLINK_NOFOLLOW) == 0
        guard preStatOK,
              preEntryOK,
              preFD.st_dev == preEntry.st_dev,
              preFD.st_ino == preEntry.st_ino,
              (expectedIno == nil || preFD.st_ino == expectedIno),
              (preFD.st_mode & S_IFMT) == S_IFREG,
              preFD.st_uid == geteuid(),
              (preFD.st_mode & 0o077) == 0,
              preFD.st_nlink == 1,
              preFD.st_size >= 0,
              preFD.st_size <= Int64(maxBytes),
              let bytes = readAllFromFD(fd, maxBytes: maxBytes),
              SHA256.hash(data: bytes) == expectedDigest else {
            if recordRejectedSaltInode, preStatOK, (preFD.st_mode & S_IFMT) == S_IFREG {
                rejectedSaltInodes.insert(DirectoryIdentity(dev: preFD.st_dev, ino: preFD.st_ino))
            }
            var err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "prepared staging file permissions, link count, identity, or contents changed before publish; existing state was preserved"
            )
            // If a foreign inode replaced a recoverable owned staging filename before publish,
            // durably seal it outside automatic cleanup eligibility (A-S3-71).
            if let expectedIno, preEntryOK, preEntry.st_ino != expectedIno,
               (preEntry.st_mode & S_IFMT) == S_IFREG, preEntry.st_uid == geteuid(),
               Self.parseOwnedStagingName(name, forFileName: fileName) != nil {
                let sealFailure = sealStagingEntryToConflict(
                    dirFD: dirFD, name: name, expectedObservedStat: preEntry,
                    fileName: fileName, txID: txID, dirValidationURL: dirValidationURL,
                    revalidateDir: true, label: label
                )
                err = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
            }
            if let protectionURL { protectedFiles[protectionURL] = err }
            throw err
        }
        var postFD = stat()
        var postEntry = stat()
        let postEntryOK = fstatat(dirFD, name, &postEntry, AT_SYMLINK_NOFOLLOW) == 0
        guard fstat(fd, &postFD) == 0,
              postEntryOK,
              postFD.st_dev == preFD.st_dev,
              postFD.st_ino == preFD.st_ino,
              postEntry.st_dev == preFD.st_dev,
              postEntry.st_ino == preFD.st_ino,
              (postFD.st_mode & S_IFMT) == S_IFREG,
              postFD.st_uid == geteuid(),
              (postFD.st_mode & 0o077) == 0,
              postFD.st_nlink == 1,
              postFD.st_size == Int64(bytes.count),
              Self.sameTimespec(postFD.st_mtimespec, preFD.st_mtimespec),
              Self.sameTimespec(postFD.st_ctimespec, preFD.st_ctimespec) else {
            if recordRejectedSaltInode {
                rejectedSaltInodes.insert(DirectoryIdentity(dev: preFD.st_dev, ino: preFD.st_ino))
            }
            var err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "prepared staging file changed before publish; existing state was preserved"
            )
            if let expectedIno, postEntryOK, postEntry.st_ino != expectedIno,
               (postEntry.st_mode & S_IFMT) == S_IFREG, postEntry.st_uid == geteuid(),
               Self.parseOwnedStagingName(name, forFileName: fileName) != nil {
                let sealFailure = sealStagingEntryToConflict(
                    dirFD: dirFD, name: name, expectedObservedStat: postEntry,
                    fileName: fileName, txID: txID, dirValidationURL: dirValidationURL,
                    revalidateDir: true, label: label
                )
                err = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
            }
            if let protectionURL { protectedFiles[protectionURL] = err }
            throw err
        }
    }

    /// Holds an already-verified file descriptor through the final cleanup boundary, re-verifies directory
    /// identity, `(st_dev, st_ino)` name-to-fd binding, private mode, `st_nlink == 1`, full `SHA-256`
    /// contents, optional live canonical proof, and post-hash metadata immediately before `unlinkat`,
    /// closing `fd` only after cleanup finishes (A-S3-19, A-S3-20, A-S3-41, N-S3-R8-02, A-S3-71).
    ///
    /// POSIX/Darwin limitation: the kernel provides no atomic `unlink_if_unchanged` syscall or mandatory
    /// lock against a non-cooperating external process holding a pre-existing writable descriptor. Holding
    /// the verified descriptor and bracketing the read + digest with pre/post metadata and identity checks
    /// immediately prior to `unlinkat` narrows exposure to the irreducible kernel `fstat -> unlinkat` gap
    /// while preserving every detectable modification or substitution permanently outside automatic
    /// cleanup eligibility as `.conflict.stage.tmp` and failing closed.
    ///
    /// - Returns: `nil` on clean unlink, or a non-fatal cleanup warning string if `performCleanupUnlink`
    ///   fails transiently (leaving the verified content-addressed file intact for later recovery).
    /// - Throws: `MetricsStoreError` (integrity failure) if directory, identity, permission, canonical, or
    ///   content verification fails at the cleanup boundary (after sealing the entry as `.conflict.stage.tmp`
    ///   when eligible and setting `protectedFiles[protectionURL]`).
    private func verifyAndUnlinkHeldFD(
        dirFD: Int32,
        name: String,
        fd: Int32,
        expectedDigestHex: String,
        expectedIno: ino_t? = nil,
        fileName: String,
        txID: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String,
        maxBytes: Int,
        revalidateDir: Bool,
        requiredCanonical: RequiredCanonicalSpec? = nil,
        requiredCanonicalAbsent: String? = nil
    ) throws -> String? {
        func preserveAndThrow(_ err: MetricsStoreError, sealObservedStat: stat?) throws -> Never {
            var finalErr = err
            if let sealObservedStat {
                let sealFailure = sealStagingEntryToConflict(
                    dirFD: dirFD,
                    name: name,
                    expectedObservedStat: sealObservedStat,
                    fileName: fileName,
                    txID: txID,
                    dirValidationURL: dirValidationURL,
                    revalidateDir: revalidateDir,
                    label: label
                )
                finalErr = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
            }
            if let protectionURL { self.protectedFiles[protectionURL] = finalErr }
            throw finalErr
        }

        let isRecoverableOwnedName = Self.parseOwnedStagingName(name, forFileName: fileName) != nil

        beforeFinalCleanupUnlinkHook?(dirValidationURL, name)
        if revalidateDir {
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
            } catch let error as MetricsStoreError {
                try preserveAndThrow(error, sealObservedStat: nil)
            }
        }

        var preFDStat = stat()
        var preEntryStat = stat()
        let preFDOK = fstat(fd, &preFDStat) == 0
        let preEntryOK = fstatat(dirFD, name, &preEntryStat, AT_SYMLINK_NOFOLLOW) == 0
        guard preFDOK,
              preEntryOK,
              preFDStat.st_dev == preEntryStat.st_dev,
              preFDStat.st_ino == preEntryStat.st_ino,
              (expectedIno == nil || preFDStat.st_ino == expectedIno),
              (preFDStat.st_mode & S_IFMT) == S_IFREG,
              preFDStat.st_uid == geteuid(),
              preFDStat.st_nlink == 1 else {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "staging file identity or link count changed before cleanup; existing file was preserved"
            )
            // When a recoverable owned staging filename holds a substituted or foreign-link regular file,
            // durably seal it to `.conflict.stage.tmp` so later recovery sweeps cannot delete it (A-S3-71).
            let sealStat: stat? = (isRecoverableOwnedName && preEntryOK
                && (preEntryStat.st_mode & S_IFMT) == S_IFREG
                && preEntryStat.st_uid == geteuid()) ? preEntryStat : nil
            try preserveAndThrow(err, sealObservedStat: sealStat)
        }

        guard (preFDStat.st_mode & 0o077) == 0, preFDStat.st_size >= 0, preFDStat.st_size <= Int64(maxBytes) else {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "staging file permissions or size changed before cleanup; modified file was preserved"
            )
            try preserveAndThrow(err, sealObservedStat: preEntryStat)
        }

        guard let finalBytes = readAllFromFD(fd, maxBytes: maxBytes) else {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "staging file could not be re-verified before cleanup; existing file was preserved"
            )
            try preserveAndThrow(err, sealObservedStat: preEntryStat)
        }

        let actualHex = Self.digestHex(SHA256.hash(data: finalBytes))
        guard actualHex == expectedDigestHex else {
            try preserveAndThrow(classifyExternalReplacement(finalBytes, label: label), sealObservedStat: preEntryStat)
        }

        // Repeat descriptor, directory-entry identity, canonical survival, and metadata checks AFTER hashing
        // immediately before unlink so a name replacement, canonical loss, or in-place write during SHA-256
        // computation cannot unlink the wrong file or lose the last surviving copy (A-S3-19, A-S3-20).
        afterFinalCleanupDigestHook?(dirValidationURL, name)
        if revalidateDir {
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
            } catch let error as MetricsStoreError {
                try preserveAndThrow(error, sealObservedStat: nil)
            }
        }
        if let req = requiredCanonical {
            switch verifyCanonicalHeld(
                dirFD: dirFD,
                fileName: req.fileName,
                expectedHex: req.expectedHex,
                requireValid: req.requireValid,
                requirePrivateMode: req.requirePrivateMode,
                requireSingleLink: req.requireSingleLink,
                expectedIno: req.expectedIno,
                disallowedIno: req.disallowedIno,
                dirValidationURL: dirValidationURL,
                label: label,
                maxBytes: maxBytes
            ) {
            case .valid:
                break
            case .decoderFailed(let decodeErr):
                // Canonical exact SHA-256 + held-fd + directory identity survived; only the decoder failed
                // transiently. Leave the staging file untouched without sealing as conflict or poisoning
                // `protectedFiles`, returning a retryable warning so healthy storage stays writable (A-S3-46).
                return "canonical decoder verification failed transiently (\(decodeErr.localizedDescription)); staging file left for retry"
            case .missingOrChanged:
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "canonical file changed, disappeared, or became invalid before staging cleanup; original copy was preserved"
                )
                try preserveAndThrow(err, sealObservedStat: preEntryStat)
            }
        }
        if let absentFileName = requiredCanonicalAbsent {
            var absentCheck = stat()
            guard fstatat(dirFD, absentFileName, &absentCheck, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "canonical file appeared externally before removal staging cleanup; staged copy was preserved"
                )
                try preserveAndThrow(err, sealObservedStat: preEntryStat)
            }
        }
        var postFDStat = stat()
        var postEntryStat = stat()
        let postFDOK = fstat(fd, &postFDStat) == 0
        let postEntryOK = fstatat(dirFD, name, &postEntryStat, AT_SYMLINK_NOFOLLOW) == 0
        let sameNameInode = postFDOK && postEntryOK
            && postFDStat.st_dev == preFDStat.st_dev && postFDStat.st_ino == preFDStat.st_ino
            && postEntryStat.st_dev == preFDStat.st_dev && postEntryStat.st_ino == preFDStat.st_ino
        let metadataUnchanged = sameNameInode
            && (postFDStat.st_mode & S_IFMT) == S_IFREG
            && postFDStat.st_uid == geteuid()
            && (postFDStat.st_mode & 0o077) == 0
            && postFDStat.st_nlink == 1
            && postFDStat.st_size == Int64(finalBytes.count)
            && Self.sameTimespec(postFDStat.st_mtimespec, preFDStat.st_mtimespec)
            && Self.sameTimespec(postFDStat.st_ctimespec, preFDStat.st_ctimespec)
        guard metadataUnchanged else {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "staging file changed after digest verification; existing file was preserved"
            )
            // Seal same-inode modifications OR substitutions sitting under recoverable owned staging names (A-S3-71).
            let sealStat: stat?
            if sameNameInode {
                sealStat = postEntryStat
            } else if isRecoverableOwnedName && postEntryOK
                && (postEntryStat.st_mode & S_IFMT) == S_IFREG
                && postEntryStat.st_uid == geteuid() {
                sealStat = postEntryStat
            } else {
                sealStat = nil
            }
            try preserveAndThrow(err, sealObservedStat: sealStat)
        }

        do {
            try performCleanupUnlink(dirFD: dirFD, name: name, label: label)
            return nil
        } catch let error as MetricsStoreError {
            return error.localizedDescription
        }
    }

    /// Error-path cleanup for an open pre-fsync temp file descriptor (`O_RDWR`):
    /// - When `expectedBytes` is `nil` (uncertain partial `write(2)` failure), preserves the uncertain file
    ///   without unlinking.
    /// - When `expectedBytes` is known (e.g. `0` bytes after `performFchmod` failure or exact full bytes after
    ///   `fsync` failure), delegates to `verifyAndUnlinkHeldFD` so in-place same-inode external modifications
    ///   and replacement directory entries are NEVER unlinked (A-S3-30).
    @discardableResult
    private func safeUnlinkOpenTempFD(
        dirFD: Int32,
        name: String,
        fd: Int32,
        expectedBytes: Data?,
        expectedIno: ino_t,
        fileName: String,
        txID: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String,
        maxBytes: Int,
        requiredCanonical: RequiredCanonicalSpec? = nil
    ) -> CleanupOutcome {
        defer { close(fd) }
        guard let expectedBytes else {
            _ = fsync(dirFD)
            return CleanupOutcome(integrityError: nil, warning: nil)
        }
        beforeErrorCleanupHook?(dirValidationURL, name)
        let expectedHex = Self.digestHex(SHA256.hash(data: expectedBytes))
        var integrityError: MetricsStoreError? = nil
        var warning: String? = nil
        do {
            warning = try verifyAndUnlinkHeldFD(
                dirFD: dirFD,
                name: name,
                fd: fd,
                expectedDigestHex: expectedHex,
                expectedIno: expectedIno,
                fileName: fileName,
                txID: txID,
                dirValidationURL: dirValidationURL,
                protectionURL: protectionURL,
                label: label,
                maxBytes: maxBytes,
                revalidateDir: true,
                requiredCanonical: requiredCanonical
            )
        } catch let err as MetricsStoreError {
            integrityError = err
        } catch {
            integrityError = .unreadableFile(file: label, reason: error.localizedDescription)
        }
        _ = fsync(dirFD)
        return CleanupOutcome(integrityError: integrityError, warning: warning)
    }

    /// Error-path cleanup for a closed content-addressed temp file: verifies created inode identity,
    /// ownership, directory chain, full SHA-256 content, optional live canonical survival, and post-hash
    /// inode binding via `verifyAndUnlinkHeldFD` before unlinking; modified, substituted, or canonical-missing
    /// staging entries are preserved untouched or as `.conflict.stage.tmp`, returning integrity errors and
    /// retryable warnings separately (A-S3-30, A-S3-42, A-S3-47, A-S3-49, A-S3-53, A-S3-71).
    @discardableResult
    private func safeUnlinkVerifiedTemp(
        dirFD: Int32,
        name: String,
        expectedDigestHex: String,
        expectedIno: ino_t,
        fileName: String,
        txID: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String,
        maxBytes: Int,
        requiredCanonical: RequiredCanonicalSpec? = nil
    ) -> CleanupOutcome {
        beforeErrorCleanupHook?(dirValidationURL, name)
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno != ENOENT {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "staging file became non-regular or symlinked during cleanup; existing file was preserved"
                )
                if let protectionURL { protectedFiles[protectionURL] = err }
                return CleanupOutcome(integrityError: err, warning: nil)
            }
            return CleanupOutcome(integrityError: nil, warning: nil)
        }
        defer { close(fd) }
        var integrityError: MetricsStoreError? = nil
        var warning: String? = nil
        do {
            warning = try verifyAndUnlinkHeldFD(
                dirFD: dirFD,
                name: name,
                fd: fd,
                expectedDigestHex: expectedDigestHex,
                expectedIno: expectedIno,
                fileName: fileName,
                txID: txID,
                dirValidationURL: dirValidationURL,
                protectionURL: protectionURL,
                label: label,
                maxBytes: maxBytes,
                revalidateDir: true,
                requiredCanonical: requiredCanonical
            )
        } catch let err as MetricsStoreError {
            integrityError = err
        } catch {
            integrityError = .unreadableFile(file: label, reason: error.localizedDescription)
        }
        _ = fsync(dirFD)
        return CleanupOutcome(integrityError: integrityError, warning: warning)
    }

    /// Resolves outstanding `.swap.tmp` files matching the verified live canonical file BEFORE a subsequent
    /// legitimate commit replaces `fileName` (A-S3-20) or BEFORE explicit user clear deletes `fileName` (A-S3-28).
    /// - When `unlinkPromoted == true` (subsequent write or automatic empty-prune removal), verifies and unlinks
    ///   `.swap.tmp` directly via `verifyAndUnlinkHeldFD` with `requiredCanonical` enforced through the final
    ///   destructive boundary, aborting on transient unlink failure without dropping canonical protection.
    /// - When `unlinkPromoted == false` (deliberate explicit user clear), re-verifies the live canonical file
    ///   via `verifyCanonicalHeld` and promotes verified swaps to `.owned.tmp` before `removeFileExplicitly`.
    /// Any mismatched, modified, or canonical-missing swap is preserved as `.conflict.stage.tmp`.
    private func resolveOwnedSwapsForLiveCanonical(
        in dirFD: Int32,
        forFileName fileName: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String,
        liveCanonicalHex: String,
        unlinkPromoted: Bool
    ) throws -> SwapResolutionOutcome {
        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
        let entryNames = try readDirectoryEntries(
            in: dirFD,
            dirURL: dirValidationURL.deletingLastPathComponent().standardizedFileURL,
            label: label
        )
        var swaps: [(name: String, parsed: ParsedOwnedStagingName)] = []
        var hadExistingOwned = false
        for name in entryNames {
            if let parsed = Self.parseOwnedStagingName(name, forFileName: fileName) {
                switch parsed {
                case .swap, .rollback, .replaceWrite, .legacyWrite:
                    swaps.append((name, parsed))
                case .owned:
                    hadExistingOwned = true
                case .createWrite, .remove:
                    break
                }
            }
        }
        if swaps.isEmpty {
            if !unlinkPromoted && hadExistingOwned, let syncErr = performDirFsync(dirFD) {
                return SwapResolutionOutcome(
                    primaryError: .writeFailed(
                        file: label,
                        reason: "directory synchronization failed before explicit clear (\(syncErr))"
                    ),
                    hasRetryableUnresolved: true
                )
            }
            return SwapResolutionOutcome(primaryError: nil, hasRetryableUnresolved: false)
        }

        let liveCanonicalIno: ino_t? = {
            var liveSt = stat()
            guard fstatat(dirFD, fileName, &liveSt, AT_SYMLINK_NOFOLLOW) == 0,
                  (liveSt.st_mode & S_IFMT) == S_IFREG else { return nil }
            return liveSt.st_ino
        }()

        let maxBytes = fileName == "salt.key" ? Self.maxSaltFileBytes : Self.maxJSONFileBytes
        var firstConflict: MetricsStoreError?
        var hasRetryableUnresolved = false
        var didSyncDir = false
        func recordConflict(_ err: MetricsStoreError) {
            if firstConflict == nil || (!firstConflict!.isIntegrityFailure && err.isIntegrityFailure) {
                firstConflict = err
            }
        }
        for item in swaps {
            let itemTxID = item.parsed.txID
            let fd = openat(dirFD, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                if errno == ENOENT { continue }
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "unexpected non-regular or symlinked staging file (\(String(cString: strerror(errno))))"
                )
                if let protectionURL { protectedFiles[protectionURL] = err }
                recordConflict(err)
                continue
            }
            defer { close(fd) }

            func sealConflict(_ err: MetricsStoreError, sealObservedStat: stat?) {
                var finalErr = err
                if let sealObservedStat {
                    let sealFailure = sealStagingEntryToConflict(
                        dirFD: dirFD,
                        name: item.name,
                        expectedObservedStat: sealObservedStat,
                        fileName: fileName,
                        txID: itemTxID,
                        dirValidationURL: dirValidationURL,
                        revalidateDir: true,
                        label: label
                    )
                    finalErr = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
                }
                if let protectionURL { self.protectedFiles[protectionURL] = finalErr }
                recordConflict(finalErr)
            }

            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_nlink == 1 else {
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file ownership, link count, or type changed externally; existing state was preserved"),
                    sealObservedStat: nil
                )
                continue
            }
            guard (st.st_mode & 0o077) == 0, st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file permissions or size changed externally; modified file was preserved"),
                    sealObservedStat: st
                )
                continue
            }
            guard let fileData = readAllFromFD(fd, maxBytes: maxBytes) else {
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file could not be verified; existing file was preserved"),
                    sealObservedStat: st
                )
                continue
            }

            let actualHex = Self.digestHex(SHA256.hash(data: fileData))
            let verifiedHex: String
            let reqCanon: RequiredCanonicalSpec
            let expectedStagingIno: ino_t?
            switch item.parsed {
            case .swap(_, let expectedHex, let newHex, let origIno, let createdIno):
                if let origIno {
                    if st.st_ino == origIno, let liveIno = liveCanonicalIno, liveIno != origIno,
                       (createdIno == nil || liveIno == createdIno),
                       actualHex == expectedHex && liveCanonicalHex == newHex {
                        verifiedHex = expectedHex
                        expectedStagingIno = origIno
                        reqCanon = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: newHex,
                            requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                            expectedIno: createdIno ?? liveIno, disallowedIno: origIno
                        )
                    } else if liveCanonicalIno == origIno && st.st_ino != origIno
                        && (createdIno == nil || st.st_ino == createdIno)
                        && actualHex == newHex && liveCanonicalHex == expectedHex {
                        verifiedHex = newHex
                        expectedStagingIno = createdIno
                        reqCanon = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: expectedHex,
                            requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                            expectedIno: origIno
                        )
                    } else {
                        let err: MetricsStoreError = (actualHex == expectedHex || actualHex == newHex)
                            ? .unreadableFile(file: label, reason: "canonical or staging file identity does not match interrupted swap; staging copy was preserved")
                            : classifyExternalReplacement(fileData, label: label)
                        sealConflict(err, sealObservedStat: st)
                        continue
                    }
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == expectedHex && liveCanonicalHex == newHex {
                    verifiedHex = expectedHex
                    expectedStagingIno = nil
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: newHex,
                        requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex && liveCanonicalHex == expectedHex {
                    verifiedHex = newHex
                    expectedStagingIno = nil
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: expectedHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else {
                    let err: MetricsStoreError = actualHex == expectedHex
                        ? .unreadableFile(file: label, reason: "canonical file does not match interrupted swap; original copy was preserved")
                        : classifyExternalReplacement(fileData, label: label)
                    sealConflict(err, sealObservedStat: st)
                    continue
                }
            case .rollback(_, let restoredHex, let uncommittedHex, let restoredIno, let createdIno):
                if let liveIno = liveCanonicalIno,
                   st.st_ino != liveIno,
                   (restoredIno == nil || liveIno == restoredIno),
                   (createdIno == nil || st.st_ino == createdIno),
                   actualHex == uncommittedHex && liveCanonicalHex == restoredHex {
                    verifiedHex = uncommittedHex
                    expectedStagingIno = createdIno
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: restoredHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: restoredIno ?? liveIno
                    )
                } else {
                    let err: MetricsStoreError = actualHex == uncommittedHex
                        ? .unreadableFile(file: label, reason: "canonical or staging file identity does not match rolled-back replacement; staging copy was preserved")
                        : classifyExternalReplacement(fileData, label: label)
                    sealConflict(err, sealObservedStat: st)
                    continue
                }
            case .replaceWrite(_, let expectedHex, let newHex, let origIno, let createdIno):
                // Inode-bound `.replaceWrite` is ALWAYS pre-commit (renamed to `.swap.tmp` before
                // `RENAME_SWAP`), so canonical MUST hold `origIno` with `expectedHex` and staging MUST
                // match `createdIno` when bound (A-S3-65, A-S3-70, A-S3-71).
                if let origIno {
                    if liveCanonicalIno == origIno && st.st_ino != origIno
                        && (createdIno == nil || st.st_ino == createdIno)
                        && actualHex == newHex && liveCanonicalHex == expectedHex {
                        verifiedHex = newHex
                        expectedStagingIno = createdIno
                        reqCanon = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: expectedHex,
                            requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                            expectedIno: origIno
                        )
                    } else {
                        let err: MetricsStoreError = actualHex == newHex
                            ? .unreadableFile(file: label, reason: "canonical or staging file identity does not match interrupted replacement; staging copy was preserved")
                            : classifyExternalReplacement(fileData, label: label)
                        sealConflict(err, sealObservedStat: st)
                        continue
                    }
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex && liveCanonicalHex == expectedHex {
                    verifiedHex = newHex
                    expectedStagingIno = nil
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: expectedHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex && liveCanonicalHex == newHex {
                    verifiedHex = newHex
                    expectedStagingIno = nil
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: newHex,
                        requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else {
                    let err: MetricsStoreError = actualHex == newHex
                        ? .unreadableFile(file: label, reason: "canonical file does not match interrupted replacement; staging copy was preserved")
                        : classifyExternalReplacement(fileData, label: label)
                    sealConflict(err, sealObservedStat: st)
                    continue
                }
            case .legacyWrite(_, let digestHex):
                if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                   actualHex == digestHex && liveCanonicalHex == digestHex {
                    verifiedHex = digestHex
                    expectedStagingIno = nil
                    reqCanon = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: digestHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else {
                    let err: MetricsStoreError = actualHex == digestHex
                        ? .unreadableFile(file: label, reason: "ambiguous legacy staging file does not match canonical file; staging copy was preserved")
                        : classifyExternalReplacement(fileData, label: label)
                    sealConflict(err, sealObservedStat: st)
                    continue
                }
            case .createWrite, .owned, .remove:
                continue
            }

            // Re-verify live canonical file via held descriptor immediately before resolution/promotion (A-S3-20, A-S3-46, A-S3-50, A-S3-55, A-S3-57, A-S3-65, A-S3-66).
            let verifiedCanonStat: stat
            switch verifyCanonicalHeld(
                dirFD: dirFD,
                fileName: reqCanon.fileName,
                expectedHex: reqCanon.expectedHex,
                requireValid: reqCanon.requireValid,
                requirePrivateMode: reqCanon.requirePrivateMode,
                requireSingleLink: reqCanon.requireSingleLink,
                expectedIno: reqCanon.expectedIno,
                disallowedIno: reqCanon.disallowedIno,
                dirValidationURL: dirValidationURL,
                label: label,
                maxBytes: maxBytes
            ) {
            case .valid(let canonStat):
                verifiedCanonStat = canonStat
            case .decoderFailed(let decodeErr):
                hasRetryableUnresolved = true
                recordConflict(.writeFailed(
                    file: label,
                    reason: "canonical decoder verification failed transiently before swap resolution (\(decodeErr.localizedDescription))"
                ))
                continue
            case .missingOrChanged:
                sealConflict(
                    .unreadableFile(file: label, reason: "canonical file changed, disappeared, or became invalid before swap resolution; original copy was preserved"),
                    sealObservedStat: st
                )
                continue
            }

            // Re-verify directory chain and fd-to-name identity + metadata before any destructive step
            // so a concurrent name replacement or in-place write during hashing is never promoted/unlinked
            // and any substituted regular staging file is durably sealed out of sweep eligibility (A-S3-19, A-S3-28, N-S3-R23-01).
            beforeSwapResolutionCheckHook?(dirValidationURL, item.name)
            try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
            var postFD = stat()
            var postEntry = stat()
            let postFDOK = fstat(fd, &postFD) == 0
            let postEntryOK = fstatat(dirFD, item.name, &postEntry, AT_SYMLINK_NOFOLLOW) == 0
            let sameInode = postFDOK && postEntryOK
                && postFD.st_dev == st.st_dev && postFD.st_ino == st.st_ino
                && postEntry.st_dev == st.st_dev && postEntry.st_ino == st.st_ino
            let unchanged = sameInode
                && (postFD.st_mode & S_IFMT) == S_IFREG
                && postFD.st_uid == geteuid()
                && (postFD.st_mode & 0o077) == 0
                && postFD.st_nlink == 1
                && postFD.st_size == Int64(fileData.count)
                && Self.sameTimespec(postFD.st_mtimespec, st.st_mtimespec)
                && Self.sameTimespec(postFD.st_ctimespec, st.st_ctimespec)
            guard unchanged else {
                let sealStat: stat?
                if sameInode {
                    sealStat = postEntry
                } else if postEntryOK && (postEntry.st_mode & S_IFMT) == S_IFREG && postEntry.st_uid == geteuid() {
                    sealStat = postEntry
                } else {
                    sealStat = nil
                }
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file changed before promotion; existing file was preserved"),
                    sealObservedStat: sealStat
                )
                continue
            }
            guard verifyCanonicalStatUnchangedFast(
                dirFD: dirFD,
                fileName: reqCanon.fileName,
                expectedStat: verifiedCanonStat,
                requirePrivateMode: reqCanon.requirePrivateMode,
                requireSingleLink: reqCanon.requireSingleLink,
                dirValidationURL: dirValidationURL,
                label: label
            ) else {
                sealConflict(
                    .unreadableFile(file: label, reason: "canonical file changed, disappeared, or became invalid before swap promotion; original copy was preserved"),
                    sealObservedStat: postEntry
                )
                continue
            }

            let ownedName = ".\(fileName).\(itemTxID).\(verifiedHex).s\(st.st_ino).owned.tmp"
            if unlinkPromoted {
                // Require durable directory synchronization before destructive recovery of `.rollback.tmp`
                // residue left by a prior failed re-tag sync (A-S3-63).
                if case .rollback = item.parsed, let syncErr = performDirFsync(dirFD) {
                    hasRetryableUnresolved = true
                    recordConflict(.writeFailed(
                        file: label,
                        reason: "directory synchronization failed before rollback recovery cleanup (\(syncErr))"
                    ))
                    continue
                }
                // Subsequent-save / automatic-remove path (A-S3-20): verify & unlink staging directly while
                // enforcing `requiredCanonical` through the final destructive boundary. Never drop canonical
                // proof by promoting to `.owned.tmp` on a transient unlink failure; surface `.writeFailed`
                // so the caller aborts before modifying the canonical file while keeping both files intact.
                do {
                    if let unlinkWarning = try verifyAndUnlinkHeldFD(
                        dirFD: dirFD,
                        name: item.name,
                        fd: fd,
                        expectedDigestHex: verifiedHex,
                        expectedIno: expectedStagingIno,
                        fileName: fileName,
                        txID: itemTxID,
                        dirValidationURL: dirValidationURL,
                        protectionURL: protectionURL,
                        label: label,
                        maxBytes: maxBytes,
                        revalidateDir: true,
                        requiredCanonical: reqCanon
                    ) {
                        _ = fsync(dirFD)
                        hasRetryableUnresolved = true
                        recordConflict(.writeFailed(file: label, reason: unlinkWarning))
                    } else {
                        _ = fsync(dirFD)
                    }
                } catch let error as MetricsStoreError {
                    recordConflict(error)
                }
            } else {
                // Deliberate explicit-clear path (A-S3-28, A-S3-59, N-S3-R16-01): durably promote verified staging to
                // `.owned.tmp` and verify directory synchronization BEFORE `removeFileExplicitly` removes the canonical
                // file. Record promotion and directory-sync errors inside the loop so tampered siblings are always
                // inspected, sealed, and prioritized over retryable errors.
                if renameatx_np(dirFD, item.name, dirFD, ownedName, UInt32(RENAME_EXCL)) != 0 {
                    let err = errno
                    hasRetryableUnresolved = true
                    recordConflict(.writeFailed(file: label, reason: String(cString: strerror(err))))
                } else if let syncErr = performDirFsync(dirFD) {
                    hasRetryableUnresolved = true
                    recordConflict(.writeFailed(file: label, reason: "directory synchronization failed after swap promotion (\(syncErr))"))
                } else {
                    didSyncDir = true
                }
            }
        }
        if !unlinkPromoted && hadExistingOwned && !didSyncDir, let syncErr = performDirFsync(dirFD) {
            hasRetryableUnresolved = true
            recordConflict(.writeFailed(file: label, reason: "directory synchronization failed before explicit clear (\(syncErr))"))
        }
        return SwapResolutionOutcome(primaryError: firstConflict, hasRetryableUnresolved: hasRetryableUnresolved)
    }

    /// Resolves outstanding `.remove.tmp` files (and preserves any orphaned canonical-bound replacement/swap/
    /// rollback/legacy staging files as conflicts) while canonical `fileName` is verified absent (`ENOENT`)
    /// BEFORE a subsequent legitimate creation publishes a new canonical file via `RENAME_EXCL` (A-S3-45, A-S3-55, N-S3-R13-01).
    /// Keeps transient cleanup failures retryable (`.writeFailed`) without poisoning `protectedFiles`,
    /// while sealing tampered or orphaned canonical-bound residue as `.conflict.stage.tmp`.
    private func resolveOwnedRemovalsForAbsentCanonical(
        in dirFD: Int32,
        forFileName fileName: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String
    ) throws -> MetricsStoreError? {
        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: dirValidationURL, label: label)
        let entryNames = try readDirectoryEntries(
            in: dirFD,
            dirURL: dirValidationURL.deletingLastPathComponent().standardizedFileURL,
            label: label
        )
        var candidates: [(name: String, parsed: ParsedOwnedStagingName)] = []
        for name in entryNames {
            if let parsed = Self.parseOwnedStagingName(name, forFileName: fileName) {
                switch parsed {
                case .remove, .swap, .rollback, .replaceWrite, .legacyWrite:
                    candidates.append((name, parsed))
                case .createWrite, .owned:
                    break
                }
            }
        }
        guard !candidates.isEmpty else { return nil }

        let maxBytes = fileName == "salt.key" ? Self.maxSaltFileBytes : Self.maxJSONFileBytes
        var firstError: MetricsStoreError?
        func recordError(_ err: MetricsStoreError) {
            if firstError == nil || (!firstError!.isIntegrityFailure && err.isIntegrityFailure) {
                firstError = err
            }
        }
        for item in candidates {
            let itemTxID = item.parsed.txID
            let fd = openat(dirFD, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                if errno == ENOENT { continue }
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "unexpected non-regular or symlinked staging file (\(String(cString: strerror(errno))))"
                )
                if let protectionURL { protectedFiles[protectionURL] = err }
                recordError(err)
                continue
            }
            defer { close(fd) }

            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_nlink == 1 else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "staging file ownership, link count, or type changed externally; existing state was preserved"
                )
                if let protectionURL { self.protectedFiles[protectionURL] = err }
                recordError(err)
                continue
            }

            func sealConflict(_ err: MetricsStoreError, sealObservedStat: stat?) {
                var finalErr = err
                if let sealObservedStat {
                    let sealFailure = sealStagingEntryToConflict(
                        dirFD: dirFD,
                        name: item.name,
                        expectedObservedStat: sealObservedStat,
                        fileName: fileName,
                        txID: itemTxID,
                        dirValidationURL: dirValidationURL,
                        revalidateDir: true,
                        label: label
                    )
                    finalErr = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
                }
                if let protectionURL { self.protectedFiles[protectionURL] = finalErr }
                recordError(finalErr)
            }
            guard (st.st_mode & 0o077) == 0, st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file permissions or size changed externally; modified file was preserved"),
                    sealObservedStat: st
                )
                continue
            }
            guard let fileData = readAllFromFD(fd, maxBytes: maxBytes) else {
                sealConflict(
                    .unreadableFile(file: label, reason: "staging file could not be verified; existing file was preserved"),
                    sealObservedStat: st
                )
                continue
            }
            guard case .remove(_, let expectedHex, let origIno) = item.parsed else {
                sealConflict(
                    .unreadableFile(
                        file: label,
                        reason: "canonical file is missing alongside interrupted replacement staging; staged copy was preserved"
                    ),
                    sealObservedStat: st
                )
                continue
            }
            guard origIno == nil || st.st_ino == origIno else {
                sealConflict(
                    .unreadableFile(
                        file: label,
                        reason: "staged removal inode does not match interrupted removal; staged copy was preserved"
                    ),
                    sealObservedStat: st
                )
                continue
            }
            guard Self.digestHex(SHA256.hash(data: fileData)) == expectedHex else {
                sealConflict(classifyExternalReplacement(fileData, label: label), sealObservedStat: st)
                continue
            }

            do {
                if let unlinkWarning = try verifyAndUnlinkHeldFD(
                    dirFD: dirFD,
                    name: item.name,
                    fd: fd,
                    expectedDigestHex: expectedHex,
                    expectedIno: origIno,
                    fileName: fileName,
                    txID: itemTxID,
                    dirValidationURL: dirValidationURL,
                    protectionURL: protectionURL,
                    label: label,
                    maxBytes: maxBytes,
                    revalidateDir: true,
                    requiredCanonicalAbsent: fileName
                ) {
                    _ = fsync(dirFD)
                    recordError(.writeFailed(file: label, reason: unlinkWarning))
                } else {
                    _ = fsync(dirFD)
                }
            } catch let error as MetricsStoreError {
                recordError(error)
            }
        }
        return firstError
    }

    /// Cleans up ONLY content-addressed, cryptographically verified Muffle staging files
    /// (`.<fileName>.<UUID>.<SHA256>.(write|owned|remove).tmp` and `.swap.tmp`) left behind by interrupted
    /// commits or failed cleanups. Holds each verified `O_NOFOLLOW` descriptor open through initial digest
    /// resolution AND post-hash identity + canonical-survival + metadata re-verification right before `unlinkat`;
    /// any content, permission, size, identity, or missing/corrupt/unrelated canonical state is NEVER deleted,
    /// is preserved as `.conflict.stage.tmp`, marks `protectionURL` protected, and surfaces an integrity error
    /// (A-S3-19, A-S3-20, A-S3-24, A-S3-28, N-S3-R8-02).
    private func cleanupOwnedStagingFiles(
        in dirFD: Int32,
        forFileName fileName: String,
        dirValidationURL: URL,
        protectionURL: URL?,
        label: String
    ) throws {
        let entryNames = try readDirectoryEntries(
            in: dirFD,
            dirURL: dirValidationURL.deletingLastPathComponent().standardizedFileURL,
            label: label
        )
        var candidates: [(name: String, parsed: ParsedOwnedStagingName)] = []
        for name in entryNames {
            if let parsed = Self.parseOwnedStagingName(name, forFileName: fileName) {
                candidates.append((name, parsed))
            }
        }
        guard !candidates.isEmpty else { return }

        let maxBytes = fileName == "salt.key" ? Self.maxSaltFileBytes : Self.maxJSONFileBytes
        let liveCanonicalSnapshot: (hex: String, ino: ino_t)? = {
            guard let held = (try? openRegularFileHeldFD(dirFD: dirFD, name: fileName, label: label, maxBytes: maxBytes)) ?? nil else {
                return nil
            }
            defer { close(held.fd) }
            return (Self.digestHex(SHA256.hash(data: held.data)), held.statInfo.st_ino)
        }()
        let liveCanonicalHex = liveCanonicalSnapshot?.hex
        let liveCanonicalIno = liveCanonicalSnapshot?.ino

        var removedAny = false
        var firstError: MetricsStoreError?
        func recordError(_ err: MetricsStoreError) {
            if firstError == nil || (!firstError!.isIntegrityFailure && err.isIntegrityFailure) {
                firstError = err
            }
        }
        for item in candidates {
            let fd = openat(dirFD, item.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if fd < 0 {
                if errno == ENOENT { continue }
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "unexpected non-regular or symlinked staging file (\(String(cString: strerror(errno))))"
                )
                if let protectionURL { protectedFiles[protectionURL] = err }
                recordError(err)
                continue
            }
            defer { close(fd) }

            var st = stat()
            let statOK = fstat(fd, &st) == 0
            // Exclusive creation uses RENAME_EXCL (no hard-link pairs), so every owned staging file has st_nlink == 1 (A-S3-24).
            let validIdentity = statOK
                && (st.st_mode & S_IFMT) == S_IFREG
                && st.st_uid == geteuid()
                && st.st_nlink == 1
            guard validIdentity else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "staging file ownership, link count, or type changed externally; existing state was preserved"
                )
                if let protectionURL { protectedFiles[protectionURL] = err }
                recordError(err)
                continue
            }

            func preserveAsConflict(_ err: MetricsStoreError) {
                let sealFailure = sealStagingEntryToConflict(
                    dirFD: dirFD,
                    name: item.name,
                    expectedObservedStat: st,
                    fileName: fileName,
                    txID: item.parsed.txID,
                    dirValidationURL: dirValidationURL,
                    revalidateDir: true,
                    label: label
                )
                let finalErr = Self.enrichConflictSealError(err, sealFailure: sealFailure, label: label)
                if let protectionURL { self.protectedFiles[protectionURL] = finalErr }
                recordError(finalErr)
            }

            guard (st.st_mode & 0o077) == 0, st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "staging file permissions or size changed externally; modified file was preserved"
                )
                preserveAsConflict(err)
                continue
            }

            guard let fileData = readAllFromFD(fd, maxBytes: maxBytes) else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "staging file could not be verified; existing file was preserved"
                )
                preserveAsConflict(err)
                continue
            }

            let actualHex = Self.digestHex(SHA256.hash(data: fileData))
            let expectedDigestHex: String
            var expectedStagingIno: ino_t? = nil
            var requiredCanonical: RequiredCanonicalSpec? = nil
            var requiredCanonicalAbsent: String? = nil
            switch item.parsed {
            case .createWrite(_, let hex, let createdIno):
                guard createdIno == nil || st.st_ino == createdIno else {
                    preserveAsConflict(
                        .unreadableFile(
                            file: label,
                            reason: "staging file inode does not match created staging identity; existing file was preserved"
                        )
                    )
                    continue
                }
                guard actualHex == hex else {
                    preserveAsConflict(classifyExternalReplacement(fileData, label: label))
                    continue
                }
                expectedDigestHex = hex
                expectedStagingIno = createdIno
            case .owned(_, let hex, let stagingIno):
                guard stagingIno == nil || st.st_ino == stagingIno else {
                    preserveAsConflict(
                        .unreadableFile(
                            file: label,
                            reason: "promoted staging file inode does not match explicit-clear identity; existing file was preserved"
                        )
                    )
                    continue
                }
                guard actualHex == hex else {
                    preserveAsConflict(classifyExternalReplacement(fileData, label: label))
                    continue
                }
                expectedDigestHex = hex
                expectedStagingIno = stagingIno
            case .legacyWrite(_, let hex):
                // Ambiguous legacy 2-part JSON `.write.tmp`: preserve unless canonical survival with exact
                // matching bytes, observed inode, and exclusive ownership can be established through unlink (A-S3-55, A-S3-65, A-S3-66).
                guard actualHex == hex else {
                    preserveAsConflict(classifyExternalReplacement(fileData, label: label))
                    continue
                }
                guard let liveHex = liveCanonicalHex, liveHex == hex,
                      let liveIno = liveCanonicalIno, st.st_ino != liveIno else {
                    preserveAsConflict(
                        .unreadableFile(
                            file: label,
                            reason: "ambiguous legacy staging file cannot confirm canonical survival; staged copy was preserved"
                        )
                    )
                    continue
                }
                expectedDigestHex = hex
                requiredCanonical = RequiredCanonicalSpec(
                    fileName: fileName, expectedHex: hex,
                    requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                    expectedIno: liveIno
                )
            case .replaceWrite(_, let expectedHex, let newHex, let origIno, let createdIno):
                // Pre-commit replacement staging: inode-bound `.write.tmp` is always pre-commit
                // (renamed to `.swap.tmp` before `RENAME_SWAP`), so canonical MUST still hold `origIno`
                // with `expectedHex` and staging MUST match `createdIno` when bound (A-S3-55, A-S3-65, A-S3-66, A-S3-70, A-S3-71).
                if let origIno {
                    if liveCanonicalIno == origIno, st.st_ino != origIno,
                       (createdIno == nil || st.st_ino == createdIno),
                       actualHex == newHex, let liveHex = liveCanonicalHex, liveHex == expectedHex {
                        expectedDigestHex = newHex
                        expectedStagingIno = createdIno
                        requiredCanonical = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: expectedHex,
                            requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                            expectedIno: origIno
                        )
                    } else {
                        let err: MetricsStoreError
                        if actualHex == newHex {
                            err = .unreadableFile(
                                file: label,
                                reason: "canonical or staging file identity is missing, invalid, or does not match interrupted replacement; staged copy was preserved"
                            )
                        } else {
                            err = classifyExternalReplacement(fileData, label: label)
                        }
                        preserveAsConflict(err)
                        continue
                    }
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex, let liveHex = liveCanonicalHex, liveHex == expectedHex {
                    expectedDigestHex = newHex
                    requiredCanonical = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: expectedHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex, let liveHex = liveCanonicalHex, liveHex == newHex {
                    expectedDigestHex = newHex
                    requiredCanonical = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: newHex,
                        requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else {
                    let err: MetricsStoreError
                    if actualHex == newHex {
                        err = .unreadableFile(
                            file: label,
                            reason: "canonical file is missing, invalid, or does not match interrupted replacement; staged copy was preserved"
                        )
                    } else {
                        err = classifyExternalReplacement(fileData, label: label)
                    }
                    preserveAsConflict(err)
                    continue
                }
            case .rollback(_, let restoredHex, let uncommittedHex, let restoredIno, let createdIno):
                // Verified rollback residue: unambiguously binds restored original A, its inode, optional created
                // uncommitted inode, and exclusive single-link ownership (A-S3-57, A-S3-62, A-S3-66, A-S3-71).
                if let liveIno = liveCanonicalIno,
                   st.st_ino != liveIno,
                   (restoredIno == nil || liveIno == restoredIno),
                   (createdIno == nil || st.st_ino == createdIno),
                   actualHex == uncommittedHex, let liveHex = liveCanonicalHex, liveHex == restoredHex {
                    expectedDigestHex = uncommittedHex
                    expectedStagingIno = createdIno
                    requiredCanonical = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: restoredHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: restoredIno ?? liveIno
                    )
                } else {
                    let err: MetricsStoreError
                    if actualHex == uncommittedHex {
                        err = .unreadableFile(
                            file: label,
                            reason: "canonical or staging file identity is missing or does not match rolled-back replacement; staged copy was preserved"
                        )
                    } else {
                        err = classifyExternalReplacement(fileData, label: label)
                    }
                    preserveAsConflict(err)
                    continue
                }
            case .remove(_, let expectedHex, let origIno):
                // Automatic removal staging file (`.remove.tmp` or `.remove.owned.tmp`): only disposable when
                // its inode matches `origIno` (when bound), its bytes match `expectedHex`, AND canonical
                // `fileName` is confirmed absent through final unlink (A-S3-42, A-S3-71, A-S3-77).
                guard origIno == nil || st.st_ino == origIno else {
                    preserveAsConflict(
                        .unreadableFile(
                            file: label,
                            reason: "staged removal inode does not match interrupted removal; staged copy was preserved"
                        )
                    )
                    continue
                }
                guard actualHex == expectedHex else {
                    preserveAsConflict(classifyExternalReplacement(fileData, label: label))
                    continue
                }
                guard liveCanonicalHex == nil else {
                    preserveAsConflict(
                        .unreadableFile(
                            file: label,
                            reason: "canonical file exists alongside interrupted removal; staged copy was preserved"
                        )
                    )
                    continue
                }
                expectedDigestHex = expectedHex
                expectedStagingIno = origIno
                requiredCanonicalAbsent = fileName
            case .swap(_, let expectedHex, let newHex, let origIno, let createdIno):
                if let origIno {
                    if st.st_ino == origIno, let liveIno = liveCanonicalIno, liveIno != origIno,
                       (createdIno == nil || liveIno == createdIno),
                       actualHex == expectedHex, let liveHex = liveCanonicalHex, liveHex == newHex {
                        // Verified superseded post-swap inode: original inode moved to `.swap.tmp` and
                        // canonical holds newly published `createdIno` with `newHex` (A-S3-50, A-S3-58, A-S3-71).
                        expectedDigestHex = expectedHex
                        expectedStagingIno = origIno
                        requiredCanonical = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: newHex,
                            requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                            expectedIno: createdIno ?? liveIno, disallowedIno: origIno
                        )
                    } else if liveCanonicalIno == origIno, st.st_ino != origIno,
                              (createdIno == nil || st.st_ino == createdIno),
                              actualHex == newHex, let liveHex = liveCanonicalHex, liveHex == expectedHex {
                        // Verified uncommitted pre-swap staging: original inode still resides at canonical `fileName`
                        // and staging holds exact `createdIno` (A-S3-58, A-S3-66, A-S3-71).
                        expectedDigestHex = newHex
                        expectedStagingIno = createdIno
                        requiredCanonical = RequiredCanonicalSpec(
                            fileName: fileName, expectedHex: expectedHex,
                            requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                            expectedIno: origIno
                        )
                    } else {
                        let err: MetricsStoreError
                        if actualHex == expectedHex || actualHex == newHex {
                            err = .unreadableFile(
                                file: label,
                                reason: "canonical or staging file identity is missing, invalid, or does not match interrupted swap; staged copy was preserved"
                            )
                        } else {
                            err = classifyExternalReplacement(fileData, label: label)
                        }
                        preserveAsConflict(err)
                        continue
                    }
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == expectedHex, let liveHex = liveCanonicalHex, liveHex == newHex {
                    // Legacy 3-part `.swap.tmp` post-swap recovery (A-S3-20, A-S3-38, A-S3-46, A-S3-50, A-S3-65).
                    expectedDigestHex = expectedHex
                    requiredCanonical = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: newHex,
                        requireValid: true, requirePrivateMode: true, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else if let liveIno = liveCanonicalIno, st.st_ino != liveIno,
                          actualHex == newHex, let liveHex = liveCanonicalHex, liveHex == expectedHex {
                    // Legacy 3-part `.swap.tmp` pre-swap recovery while canonical destination holds `expectedHex`.
                    expectedDigestHex = newHex
                    requiredCanonical = RequiredCanonicalSpec(
                        fileName: fileName, expectedHex: expectedHex,
                        requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                        expectedIno: liveIno
                    )
                } else {
                    let err: MetricsStoreError
                    if actualHex == expectedHex {
                        err = .unreadableFile(
                            file: label,
                            reason: "canonical file is missing, invalid, or does not match interrupted swap; original copy was preserved"
                        )
                    } else {
                        err = classifyExternalReplacement(fileData, label: label)
                    }
                    preserveAsConflict(err)
                    continue
                }
            }

            // Require durable directory synchronization before destructive recovery of `.rollback.tmp`
            // residue left by a prior failed re-tag sync (A-S3-63).
            if case .rollback = item.parsed, let syncErr = performDirFsync(dirFD) {
                recordError(.writeFailed(
                    file: label,
                    reason: "directory synchronization failed before rollback recovery cleanup (\(syncErr))"
                ))
                continue
            }

            // Hold `fd` open through final boundary re-verification (including directory chain for salt.key
            // and canonical survival for `.swap.tmp`) and `unlinkat` (A-S3-19, A-S3-20, N-S3-R8-02, A-S3-71).
            do {
                if let cleanupWarning = try verifyAndUnlinkHeldFD(
                    dirFD: dirFD,
                    name: item.name,
                    fd: fd,
                    expectedDigestHex: expectedDigestHex,
                    expectedIno: expectedStagingIno,
                    fileName: fileName,
                    txID: item.parsed.txID,
                    dirValidationURL: dirValidationURL,
                    protectionURL: protectionURL,
                    label: label,
                    maxBytes: maxBytes,
                    revalidateDir: true,
                    requiredCanonical: requiredCanonical,
                    requiredCanonicalAbsent: requiredCanonicalAbsent
                ) {
                    recordError(.writeFailed(file: label, reason: cleanupWarning))
                } else {
                    removedAny = true
                }
            } catch let error as MetricsStoreError {
                recordError(error)
            }
        }
        if removedAny {
            _ = fsync(dirFD)
        }
        if let firstError {
            throw firstError
        }
    }

    private func protectDeviceIDs(_ ids: [String], with err: MetricsStoreError) {
        for devID in ids where Self.isSafeComponent(devID) {
            protectedFiles[historyURL(for: devID)] = err
            protectedFiles[batteryURL(for: devID)] = err
        }
    }

    private func verifyDirectoryFD(
        _ fd: Int32,
        canonicalURL: URL,
        enforcePrivateMode: Bool,
        label: String,
        forWrite: Bool,
        checkExactSpelling: Bool = true
    ) throws {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let reason = String(cString: strerror(errno))
            throw forWrite
                ? MetricsStoreError.writeFailed(file: label, reason: reason)
                : MetricsStoreError.unreadableFile(file: label, reason: reason)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "path is not a directory")
        }
        guard st.st_uid == geteuid() else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "directory owner mismatch")
        }
        let identity = DirectoryIdentity(dev: st.st_dev, ino: st.st_ino)
        let key = canonicalURL.standardizedFileURL.path
        let expectedName = canonicalURL.standardizedFileURL.lastPathComponent
        let devicesPrefix = devicesRootURL.standardizedFileURL.path + "/"

        // Verify exact on-disk directory entry spelling via F_GETPATH so case-only renames on
        // case-insensitive APFS cannot silently alias a renamed directory under its old spelling (A-S3-34).
        if checkExactSpelling {
            let liveName = Self.liveDirectoryBasename(forFD: fd)
            if liveName == nil || liveName != expectedName {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "directory name changed externally; existing state was preserved"
                )
                var idsToProtect: [String] = []
                if key.hasPrefix(devicesPrefix) {
                    idsToProtect.append(String(key.dropFirst(devicesPrefix.count)))
                    if let movedID = liveDeviceSiblingID(forFD: fd) {
                        idsToProtect.append(movedID)
                    }
                }
                if let existingPath = trustedDirectoryPathsByIdentity[identity], existingPath.hasPrefix(devicesPrefix) {
                    idsToProtect.append(String(existingPath.dropFirst(devicesPrefix.count)))
                }
                protectDeviceIDs(idsToProtect, with: err)
                throw err
            }
        }

        if let existing = trustedDirectories[key] {
            guard existing == identity else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "directory was replaced externally; existing state was preserved")
            }
        }
        // Reject reassignment of an established directory inode to a different path (including
        // renamed device directories and case-only renames on case-insensitive volumes, A-S3-34).
        if let existingPath = trustedDirectoryPathsByIdentity[identity], existingPath != key {
            let err = MetricsStoreError.unreadableFile(
                file: label,
                reason: "directory identity already belongs to another trusted path; existing state was preserved"
            )
            var idsToProtect: [String] = []
            for candidatePath in [existingPath, key] where candidatePath.hasPrefix(devicesPrefix) {
                idsToProtect.append(String(candidatePath.dropFirst(devicesPrefix.count)))
            }
            protectDeviceIDs(idsToProtect, with: err)
            throw err
        }
        if enforcePrivateMode {
            try performFchmod(fd, mode: 0o700, label: label)
        }
        if trustedDirectories[key] == nil {
            trustedDirectories[key] = identity
            trustedDirectoryPathsByIdentity[identity] = key
        }
    }

    /// Opens `dirURL` without following a symlink at `dirURL` or its immediate parent directory,
    /// verifies owner + established `(st_dev, st_ino)` on both immediate parent and `dirURL`,
    /// and enforces `0o700` when creating/writing.
    private func openDirectoryAnchored(_ dirURL: URL, createIfMissing: Bool, label: String, forWrite: Bool) throws -> Int32 {
        let normalized = dirURL.standardizedFileURL
        let name = normalized.lastPathComponent
        let parent = normalized.deletingLastPathComponent().standardizedFileURL
        guard Self.isSafeComponent(name) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "invalid directory name")
        }

        // Open immediate parent without following a symlink at parent itself (blocks substituted `Muffle` symlink).
        var parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if parentFD < 0 {
            let err = errno
            if err == ENOENT {
                if !createIfMissing { return -1 }
                let grand = parent.deletingLastPathComponent().standardizedFileURL
                let parentName = parent.lastPathComponent
                guard Self.isSafeComponent(parentName) else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: "invalid parent directory name")
                }
                let grandFD = open(grand.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if grandFD < 0 {
                    guard errno == ENOENT else {
                        throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
                    }
                    do {
                        try fileManager.createDirectory(at: grand, withIntermediateDirectories: true)
                    } catch {
                        throw MetricsStoreError.writeFailed(file: label, reason: error.localizedDescription)
                    }
                    let retryGrand = open(grand.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    guard retryGrand >= 0 else {
                        throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
                    }
                    defer { close(retryGrand) }
                    if mkdirat(retryGrand, parentName, 0o700) != 0 && errno != EEXIST {
                        throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
                    }
                    parentFD = openat(retryGrand, parentName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                } else {
                    defer { close(grandFD) }
                    if mkdirat(grandFD, parentName, 0o700) != 0 && errno != EEXIST {
                        throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
                    }
                    parentFD = openat(grandFD, parentName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                guard parentFD >= 0 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
                }
            } else {
                throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
            }
        }
        defer { close(parentFD) }

        // Verify immediate parent is a real directory owned by the active user with stable identity (A-S3-06).
        try verifyDirectoryFD(parentFD, canonicalURL: parent, enforcePrivateMode: false, label: label, forWrite: forWrite, checkExactSpelling: false)

        var fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                if !createIfMissing { return -1 }
                if mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST {
                    throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
                }
                fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
                }
            } else {
                throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
            }
        }
        do {
            try verifyDirectoryFD(fd, canonicalURL: normalized, enforcePrivateMode: createIfMissing, label: label, forWrite: forWrite)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private func openSubdirFD(
        parentFD: Int32,
        parentURL: URL,
        name: String,
        createIfMissing: Bool,
        label: String,
        forWrite: Bool
    ) throws -> Int32 {
        guard Self.isSafeComponent(name) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "invalid path component")
        }
        let childURL = parentURL.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        var fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                if !createIfMissing { return -1 }
                if mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST {
                    throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
                }
                fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
                }
            } else {
                throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
            }
        }
        do {
            try verifyDirectoryFD(fd, canonicalURL: childURL, enforcePrivateMode: createIfMissing, label: label, forWrite: forWrite)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private func openDeviceDirectoryFD(deviceID: String, createIfMissing: Bool, label: String, forWrite: Bool) throws -> Int32 {
        guard Self.isSafeComponent(deviceID) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "invalid device identifier")
        }
        let baseFD = try openDirectoryAnchored(baseDirectory, createIfMissing: createIfMissing, label: label, forWrite: forWrite)
        guard baseFD >= 0 else { return -1 }
        defer { close(baseFD) }

        let devicesFD = try openSubdirFD(
            parentFD: baseFD, parentURL: baseDirectory, name: "devices",
            createIfMissing: createIfMissing, label: label, forWrite: forWrite
        )
        guard devicesFD >= 0 else { return -1 }
        defer { close(devicesFD) }

        return try openSubdirFD(
            parentFD: devicesFD, parentURL: devicesRootURL, name: deviceID,
            createIfMissing: createIfMissing, label: label, forWrite: forWrite
        )
    }

    /// Revalidates the live canonical directory chain against `dirFD`'s `(st_dev, st_ino)` identity
    /// and exact on-disk entry spelling so a directory moved, renamed, case-renamed, or replaced after
    /// initial open can never accept cleanup, trust registration, `fchmod`, or retention writes (A-S3-18, A-S3-34).
    private func revalidateDirectoryChain(dirFD: Int32, forFileURL url: URL, label: String) throws {
        let dirURL = url.deletingLastPathComponent().standardizedFileURL
        let dirPath = dirURL.path
        let expectedName = dirURL.lastPathComponent
        let parentPath = dirURL.deletingLastPathComponent().standardizedFileURL.path
        let isDeviceDir = parentPath == devicesRootURL.path

        func protectMismatch(_ err: MetricsStoreError) {
            guard isDeviceDir else { return }
            var ids: [String] = [expectedName]
            if let movedID = liveDeviceSiblingID(forFD: dirFD) {
                ids.append(movedID)
            }
            protectDeviceIDs(ids, with: err)
        }

        var fdStat = stat()
        guard fstat(dirFD, &fdStat) == 0 else {
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
        }
        let liveBase = Self.liveDirectoryBasename(forFD: dirFD)
        guard liveBase == expectedName else {
            let err = MetricsStoreError.unreadableFile(file: label, reason: "directory name changed externally; existing state was preserved")
            protectMismatch(err)
            throw err
        }

        let expectedIdentity = DirectoryIdentity(dev: fdStat.st_dev, ino: fdStat.st_ino)
        let liveFD: Int32
        do {
            if dirPath == baseDirectory.path {
                liveFD = try openDirectoryAnchored(baseDirectory, createIfMissing: false, label: label, forWrite: false)
            } else if isDeviceDir {
                liveFD = try openDeviceDirectoryFD(deviceID: expectedName, createIfMissing: false, label: label, forWrite: false)
            } else {
                throw MetricsStoreError.unreadableFile(file: label, reason: "unexpected metrics directory path")
            }
        } catch let error as MetricsStoreError {
            protectMismatch(error)
            throw error
        }
        guard liveFD >= 0 else {
            let err = MetricsStoreError.unreadableFile(file: label, reason: "directory was replaced or removed externally; existing state was preserved")
            protectMismatch(err)
            throw err
        }
        defer { close(liveFD) }

        var liveStat = stat()
        guard fstat(liveFD, &liveStat) == 0 else {
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
        }
        guard DirectoryIdentity(dev: liveStat.st_dev, ino: liveStat.st_ino) == expectedIdentity else {
            let err = MetricsStoreError.unreadableFile(file: label, reason: "directory was replaced externally; existing state was preserved")
            protectMismatch(err)
            throw err
        }
    }

    /// Reads a regular file via `openat(..., O_NOFOLLOW | O_NONBLOCK)` and `fstat`.
    /// Returns `nil` ONLY when the file does not exist (`ENOENT`); symlinks, FIFOs, directories,
    /// wrong-owner files, loose-mode salt files, and oversized files throw `MetricsStoreError.unreadableFile`.
    private func readRegularFile(
        dirFD: Int32,
        name: String,
        label: String,
        maxBytes: Int,
        requirePrivateMode: Bool = false
    ) throws -> Data? {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return nil }
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(err)))
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "not a regular file")
        }
        guard st.st_uid == geteuid() else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "file owner mismatch")
        }
        if requirePrivateMode, (st.st_mode & 0o077) != 0 {
            throw MetricsStoreError.unreadableFile(file: label, reason: "file permissions are not private")
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw MetricsStoreError.unreadableFile(file: label, reason: "file size out of bounds")
        }

        var result = Data()
        if st.st_size > 0 {
            result.reserveCapacity(Int(st.st_size))
        }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let ptr = buf.baseAddress else { return 0 }
                return read(fd, ptr, buf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw MetricsStoreError.unreadableFile(file: label, reason: String(cString: strerror(errno)))
            }
            if n == 0 { break }
            if result.count + n > maxBytes {
                throw MetricsStoreError.unreadableFile(file: label, reason: "file size out of bounds")
            }
            result.append(chunk, count: n)
        }
        return result
    }

    private func recordIfIntegrity(_ error: MetricsStoreError, url: URL) {
        if error.isIntegrityFailure {
            protectedFiles[url] = error
        }
    }

    /// Centralized missing-trusted-file guard (A-S3-04, N-S3-02):
    /// If `url` previously held a trusted digest, an unexpected absence (missing file or ancestor directory)
    /// MUST protect the file and fail closed; legitimate `.absent` state stays unaffected.
    private func failIfTrustedExternallyRemoved(url: URL, label: String) throws {
        if case .digest = trustedState[url] {
            let err = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
            protectedFiles[url] = err
            throw err
        }
    }

    // MARK: - Sync Operations

    /// Reads and verifies `salt.key` while holding its `O_NOFOLLOW` descriptor open across
    /// directory-chain revalidation, private-mode/owner checks, optional single-link ownership check,
    /// full read, and post-read identity/metadata verification so a displaced directory or hard-linked
    /// fresh salt can never supply a cached device identity (A-S3-29, A-S3-35, A-S3-54, N-S3-R15-01).
    private func readVerifiedPublishedSalt(baseFD: Int32, requireSingleLink: Bool = false) throws -> (data: Data, identity: DirectoryIdentity)? {
        try revalidateDirectoryChain(dirFD: baseFD, forFileURL: saltURL, label: "salt.key")
        let fd = openat(baseFD, "salt.key", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                try revalidateDirectoryChain(dirFD: baseFD, forFileURL: saltURL, label: "salt.key")
                return nil
            }
            if err == ELOOP {
                throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "refusing to follow symlink")
            }
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: String(cString: strerror(err)))
        }
        defer { close(fd) }

        var preFDStat = stat()
        var preEntryStat = stat()
        guard fstat(fd, &preFDStat) == 0,
              fstatat(baseFD, "salt.key", &preEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
              preFDStat.st_dev == preEntryStat.st_dev,
              preFDStat.st_ino == preEntryStat.st_ino,
              (preFDStat.st_mode & S_IFMT) == S_IFREG,
              preFDStat.st_uid == geteuid() else {
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "salt file identity or ownership invalid")
        }
        let saltID = DirectoryIdentity(dev: preFDStat.st_dev, ino: preFDStat.st_ino)
        if rejectedSaltInodes.contains(saltID) {
            throw MetricsStoreError.unreadableFile(
                file: "salt.key",
                reason: "salt inode was previously rejected as compromised; replace with a safe private salt file"
            )
        }
        guard !requireSingleLink || preFDStat.st_nlink == 1 else {
            rejectedSaltInodes.insert(saltID)
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "salt file has multiple hard links")
        }
        guard (preFDStat.st_mode & 0o077) == 0 else {
            if requireSingleLink { rejectedSaltInodes.insert(saltID) }
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "file permissions are not private")
        }
        guard preFDStat.st_size >= 0, preFDStat.st_size <= Int64(Self.maxSaltFileBytes) else {
            if requireSingleLink { rejectedSaltInodes.insert(saltID) }
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "file size out of bounds")
        }
        guard let bytes = readAllFromFD(fd, maxBytes: Self.maxSaltFileBytes) else {
            if requireSingleLink { rejectedSaltInodes.insert(saltID) }
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "salt file could not be read cleanly")
        }

        try revalidateDirectoryChain(dirFD: baseFD, forFileURL: saltURL, label: "salt.key")
        var postFDStat = stat()
        var postEntryStat = stat()
        guard fstat(fd, &postFDStat) == 0,
              fstatat(baseFD, "salt.key", &postEntryStat, AT_SYMLINK_NOFOLLOW) == 0,
              postFDStat.st_dev == preFDStat.st_dev,
              postFDStat.st_ino == preFDStat.st_ino,
              postEntryStat.st_dev == preFDStat.st_dev,
              postEntryStat.st_ino == preFDStat.st_ino,
              (postFDStat.st_mode & S_IFMT) == S_IFREG,
              postFDStat.st_uid == geteuid(),
              (postFDStat.st_mode & 0o077) == 0,
              (!requireSingleLink || postFDStat.st_nlink == 1),
              postFDStat.st_size == Int64(bytes.count),
              Self.sameTimespec(postFDStat.st_mtimespec, preFDStat.st_mtimespec),
              Self.sameTimespec(postFDStat.st_ctimespec, preFDStat.st_ctimespec) else {
            if requireSingleLink { rejectedSaltInodes.insert(saltID) }
            throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "published salt changed during read; identity was not cached")
        }
        return (bytes, saltID)
    }

    func loadOrCreateSaltSync() throws -> (Data, String?) {
        try queue.sync {
            let baseFD = try openDirectoryAnchored(baseDirectory, createIfMissing: true, label: "salt.key", forWrite: true)
            defer { close(baseFD) }

            // Preserve v0.3.0 compatibility for genuinely pre-existing private regular salt files (32...4096 bytes);
            // once absence has been confirmed in this store (`observedAbsentSalt`), require single-link ownership on
            // any subsequently published concurrent salt across retries (A-S3-06, A-S3-35, A-S3-54, A-S3-64).
            if let existing = try readVerifiedPublishedSalt(baseFD: baseFD, requireSingleLink: observedAbsentSalt) {
                if existing.data.count >= 32 {
                    return (existing.data, nil)
                }
                if observedAbsentSalt {
                    rejectedSaltInodes.insert(existing.identity)
                }
                throw MetricsStoreError.unreadableFile(file: "salt.key", reason: "key truncated")
            }
            observedAbsentSalt = true

            var bytes = [UInt8](repeating: 0, count: 32)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let data: Data
            if status == errSecSuccess {
                data = Data(bytes)
            } else {
                var rng = SystemRandomNumberGenerator()
                data = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
            }

            let txID = UUID().uuidString
            let saltHex = Self.digestHex(SHA256.hash(data: data))
            let stageName = ".salt.key.\(txID).stage.tmp"
            let fd = openat(baseFD, stageName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                throw MetricsStoreError.writeFailed(file: "salt.key", reason: String(cString: strerror(errno)))
            }
            guard let createdSaltIdentity = captureCreatedFileIdentity(fd) else {
                close(fd)
                throw MetricsStoreError.writeFailed(
                    file: "salt.key",
                    reason: "failed to capture created salt staging identity; temporary file left intact"
                )
            }
            rejectedSaltInodes.remove(createdSaltIdentity)
            // Record `createdSaltIdentity` as rejected on ANY exit path other than clean verified
            // publication so a hard link to `salt.key` planted during any pre-publish or cleanup
            // failure can never be accepted by a subsequent legacy lookup (A-S3-54, N-S3-R18-02, A-S3-71).
            var createdInodePublishedCleanly = false
            defer {
                if !createdInodePublishedCleanly {
                    rejectedSaltInodes.insert(createdSaltIdentity)
                }
            }
            do {
                try performFchmod(fd, mode: S_IRUSR | S_IWUSR, label: "salt.key")
            } catch let error as MetricsStoreError {
                let cleanupOutcome = safeUnlinkOpenTempFD(
                    dirFD: baseFD, name: stageName, fd: fd, expectedBytes: Data(),
                    expectedIno: createdSaltIdentity.ino,
                    fileName: "salt.key", txID: txID, dirValidationURL: saltURL,
                    protectionURL: nil, label: "salt.key", maxBytes: Self.maxSaltFileBytes
                )
                throw Self.mergeCleanupOutcome(error, outcome: cleanupOutcome, label: "salt.key")
            }
            let (writeError, verifiedWritten) = writeAllAndFsync(data: data, fd: fd)
            if let writeError {
                let cleanupOutcome = safeUnlinkOpenTempFD(
                    dirFD: baseFD, name: stageName, fd: fd, expectedBytes: verifiedWritten,
                    expectedIno: createdSaltIdentity.ino,
                    fileName: "salt.key", txID: txID, dirValidationURL: saltURL,
                    protectionURL: nil, label: "salt.key", maxBytes: Self.maxSaltFileBytes
                )
                throw Self.mergeCleanupOutcome(
                    .writeFailed(file: "salt.key", reason: writeError),
                    outcome: cleanupOutcome, label: "salt.key"
                )
            }
            close(fd)

            let tempName = ".salt.key.\(txID).\(saltHex).s\(createdSaltIdentity.ino).write.tmp"
            guard renameatx_np(baseFD, stageName, baseFD, tempName, UInt32(RENAME_EXCL)) == 0 else {
                let err = errno
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: baseFD, name: stageName, expectedDigestHex: saltHex,
                    expectedIno: createdSaltIdentity.ino,
                    fileName: "salt.key", txID: txID, dirValidationURL: saltURL,
                    protectionURL: nil, label: "salt.key", maxBytes: Self.maxSaltFileBytes
                )
                throw Self.mergeCleanupOutcome(
                    .writeFailed(file: "salt.key", reason: String(cString: strerror(err))),
                    outcome: cleanupOutcome, label: "salt.key"
                )
            }

            beforeCommitHook?(.create(saltURL))
            do {
                try revalidateDirectoryChain(dirFD: baseFD, forFileURL: saltURL, label: "salt.key")
            } catch let error as MetricsStoreError {
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: baseFD, name: tempName, expectedDigestHex: saltHex,
                    expectedIno: createdSaltIdentity.ino,
                    fileName: "salt.key", txID: txID, dirValidationURL: saltURL,
                    protectionURL: nil, label: "salt.key", maxBytes: Self.maxSaltFileBytes
                )
                throw Self.mergeCleanupOutcome(error, outcome: cleanupOutcome, label: "salt.key")
            }
            // Enforce private 0600 mode, single-link ownership, exact created inode, and exact bytes on prepared
            // salt staging BEFORE publishing to canonical `salt.key`, recording any rejected prepared inode so a
            // direct hard link to `salt.key` cannot be accepted on the next lookup (A-S3-54, N-S3-R15-01, A-S3-71).
            do {
                try verifyPreparedStagingBeforePublish(
                    dirFD: baseFD,
                    name: tempName,
                    expectedDigest: SHA256.hash(data: data),
                    expectedIno: createdSaltIdentity.ino,
                    fileName: "salt.key",
                    txID: txID,
                    dirValidationURL: saltURL,
                    protectionURL: nil,
                    label: "salt.key",
                    maxBytes: Self.maxSaltFileBytes,
                    recordRejectedSaltInode: true
                )
            } catch {
                rejectedSaltInodes.insert(createdSaltIdentity)
                throw error
            }
            // Use atomic exclusive rename (RENAME_EXCL) so creation leaves zero hard-link pairs (A-S3-24).
            let renameRes = renameatx_np(baseFD, tempName, baseFD, "salt.key", UInt32(RENAME_EXCL))
            let renameErr = errno
            if renameRes == 0 {
                beforeSaltPublishVerifyHook?(saltURL)
                // Verify canonical directory chain + newly published regular private single-link `salt.key`,
                // exact created inode identity, and exact bytes BEFORE caching (A-S3-29, A-S3-35, A-S3-54,
                // N-S3-R15-01, N-S3-R21-02, N-S3-R22-01).
                // On mismatch, `createdInodePublishedCleanly` stays `false` so `defer` records `createdSaltIdentity`
                // in `rejectedSaltInodes`. If a distinct inode carries the exact copied newly generated 256-bit
                // secret (`published.data == data`), also reject `published.identity`; a distinct-bytes valid
                // single-link concurrent replacement (`altSalt`, `published.data != data`) remains permitted on retry.
                let published = try readVerifiedPublishedSalt(baseFD: baseFD, requireSingleLink: true)
                guard let published,
                      published.identity == createdSaltIdentity,
                      published.data == data else {
                    if let published, published.identity != createdSaltIdentity, published.data == data {
                        rejectedSaltInodes.insert(published.identity)
                    }
                    throw MetricsStoreError.unreadableFile(
                        file: "salt.key",
                        reason: "published salt changed, hard-linked, replaced, or missing; identity was not cached"
                    )
                }
                createdInodePublishedCleanly = true
                _ = fsync(baseFD)
                return (data, nil)
            }
            // Reject `createdSaltIdentity` IMMEDIATELY before cleanup so even if an adversary moves our
            // staging inode onto `salt.key` during `safeUnlinkVerifiedTemp`, concurrent verification below
            // cannot accept or cache our own unverified staging inode (A-S3-54).
            rejectedSaltInodes.insert(createdSaltIdentity)
            let saltCleanupOutcome = safeUnlinkVerifiedTemp(
                dirFD: baseFD, name: tempName, expectedDigestHex: saltHex,
                expectedIno: createdSaltIdentity.ino,
                fileName: "salt.key", txID: txID, dirValidationURL: saltURL,
                protectionURL: nil, label: "salt.key", maxBytes: Self.maxSaltFileBytes
            )
            if renameErr == EEXIST {
                // ALWAYS validate concurrent published salt ownership (and record any unsafe concurrent inode
                // in `rejectedSaltInodes`) BEFORE evaluating conflict-seal errors (A-S3-35, A-S3-53, A-S3-54).
                let concurrentSalt: (data: Data, identity: DirectoryIdentity)?
                do {
                    concurrentSalt = try readVerifiedPublishedSalt(baseFD: baseFD, requireSingleLink: true)
                } catch let readErr as MetricsStoreError {
                    throw Self.mergeCleanupOutcome(readErr, outcome: saltCleanupOutcome, label: "salt.key")
                } catch {
                    throw Self.mergeCleanupOutcome(
                        .unreadableFile(file: "salt.key", reason: error.localizedDescription),
                        outcome: saltCleanupOutcome,
                        label: "salt.key"
                    )
                }
                if let concurrent = concurrentSalt, concurrent.data.count < 32 {
                    rejectedSaltInodes.insert(concurrent.identity)
                }
                // Consistently reject a distinct inode carrying copied freshly generated 256-bit secret bytes
                // across both clean publish and concurrent EEXIST branches (N-S3-R22-01, A-S3-79).
                if let concurrent = concurrentSalt, concurrent.data == data {
                    rejectedSaltInodes.insert(concurrent.identity)
                    throw Self.mergeCleanupOutcome(
                        .unreadableFile(
                            file: "salt.key",
                            reason: "concurrent salt carries copied generated salt bytes; identity was not cached"
                        ),
                        outcome: saltCleanupOutcome,
                        label: "salt.key"
                    )
                }
                if let integrityErr = saltCleanupOutcome.integrityError,
                   integrityErr.localizedDescription.contains("conflict seal failed") {
                    throw Self.appendWarning(integrityErr, prefix: "staging cleanup warning", warning: saltCleanupOutcome.warning, label: "salt.key")
                }
                if let concurrent = concurrentSalt, concurrent.data.count >= 32 {
                    // Surface any sealed staging tampering diagnostic alongside the valid concurrent salt (A-S3-60).
                    let diagnostic: String?
                    if let integrityErr = saltCleanupOutcome.integrityError {
                        diagnostic = Self.appendWarning(
                            integrityErr,
                            prefix: "staging cleanup warning",
                            warning: saltCleanupOutcome.warning,
                            label: "salt.key"
                        ).localizedDescription
                    } else {
                        diagnostic = saltCleanupOutcome.warning
                    }
                    return (concurrent.data, diagnostic)
                }
                throw Self.mergeCleanupOutcome(
                    .unreadableFile(file: "salt.key", reason: "key truncated or unsafe"),
                    outcome: saltCleanupOutcome, label: "salt.key"
                )
            }
            throw Self.mergeCleanupOutcome(
                .writeFailed(file: "salt.key", reason: String(cString: strerror(renameErr))),
                outcome: saltCleanupOutcome, label: "salt.key"
            )
        }
    }

    func loadIndexSync() throws -> MetricsIndexFile {
        try queue.sync {
            if let error = protectedFiles[indexURL] { throw error }
            let baseFD: Int32
            do {
                baseFD = try openDirectoryAnchored(baseDirectory, createIfMissing: false, label: "index.json", forWrite: false)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: indexURL)
                throw error
            }
            guard baseFD >= 0 else {
                try failIfTrustedExternallyRemoved(url: indexURL, label: "index.json")
                if trustedState[indexURL] == nil { trustedState[indexURL] = .absent }
                return MetricsIndexFile()
            }
            defer { close(baseFD) }
            return try readVersionedJSON(dirFD: baseFD, fileName: "index.json", url: indexURL, label: "index.json") {
                try BloodMetricsBridge.decodeIndexJSON($0, label: "index.json", supportedVersion: MetricsIndexFile.currentSchemaVersion)
            } ?? MetricsIndexFile()
        }
    }

    func saveIndexCommitSync(_ index: MetricsIndexFile) throws -> IndexCommitOutcome {
        try queue.sync {
            if let error = protectedFiles[indexURL] { throw error }
            let baseFD: Int32
            do {
                baseFD = try openDirectoryAnchored(baseDirectory, createIfMissing: true, label: "index.json", forWrite: true)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: indexURL)
                throw error
            }
            defer { close(baseFD) }
            let data = try BloodMetricsBridge.encodeIndexJSON(index, label: "index.json")
            do {
                let warning = try atomicPrivateWrite(data, dirFD: baseFD, fileName: "index.json", url: indexURL, label: "index.json")
                return IndexCommitOutcome(cleanupWarning: warning, integrityConflict: nil)
            } catch let wrapped as CommittedWithStagingConflict {
                return IndexCommitOutcome(cleanupWarning: nil, integrityConflict: wrapped.underlying)
            }
        }
    }

    func saveIndexSync(_ index: MetricsIndexFile) throws -> String? {
        let outcome = try saveIndexCommitSync(index)
        if let conflict = outcome.integrityConflict { throw conflict }
        return outcome.cleanupWarning
    }

    func loadHistorySync(deviceID: String) throws -> HistoryStoreFile {
        try queue.sync {
            let url = historyURL(for: deviceID)
            if let error = protectedFiles[url] { throw error }
            let devFD: Int32
            do {
                devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "history.json", forWrite: false)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: url)
                throw error
            }
            guard devFD >= 0 else {
                try failIfTrustedExternallyRemoved(url: url, label: "history.json")
                if trustedState[url] == nil { trustedState[url] = .absent }
                return HistoryStoreFile()
            }
            defer { close(devFD) }
            return try readVersionedJSON(dirFD: devFD, fileName: "history.json", url: url, label: "history.json") {
                try BloodMetricsBridge.decodeHistoryJSON($0, label: "history.json", supportedVersion: HistoryStoreFile.currentSchemaVersion)
            } ?? HistoryStoreFile()
        }
    }

    func saveHistorySync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64?) throws -> String? {
        try queue.sync {
            try writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: false, anchoredDirFD: nil)
        }
    }

    func persistHistorySync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) throws -> String? {
        beforeSyncPersistHook?(historyURL(for: deviceID))
        return try queue.sync {
            try writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty, anchoredDirFD: nil)
        }
    }

    func persistHistoryAsync(_ history: HistoryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) async -> (MetricsStoreError?, String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let warning = try self.writeHistoryLocked(history, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty, anchoredDirFD: nil)
                    continuation.resume(returning: (nil, warning))
                } catch let error as MetricsStoreError {
                    continuation.resume(returning: (error, nil))
                } catch {
                    continuation.resume(returning: (MetricsStoreError.writeFailed(file: "history.json", reason: error.localizedDescription), nil))
                }
            }
        }
    }

    /// Ensures any existing `.owned.tmp` residue from an earlier promotion-sync failure is durably
    /// synchronized before `removeFileExplicitly`, even when canonical `fileName` is unreadable (A-S3-59).
    private func ensureOwnedResidueSyncedBeforeExplicitClear(
        in dirFD: Int32,
        forFileName fileName: String,
        dirURL: URL,
        label: String
    ) throws {
        let entryNames = try readDirectoryEntries(in: dirFD, dirURL: dirURL, label: label)
        let hasOwned = entryNames.contains {
            if case .owned? = Self.parseOwnedStagingName($0, forFileName: fileName) { return true }
            return false
        }
        if hasOwned, let syncErr = performDirFsync(dirFD) {
            throw MetricsStoreError.writeFailed(
                file: label,
                reason: "directory synchronization failed before explicit clear (\(syncErr))"
            )
        }
    }

    func removeHistorySync(deviceID: String) throws -> String? {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        beforeRemoveSyncQueueHook?(kind)
        return try queue.sync {
            let url = historyURL(for: deviceID)
            let devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "history.json", forWrite: true)
            if devFD >= 0 {
                defer { close(devFD) }
                // Durably promote verified `.swap.tmp` files to `.owned.tmp` BEFORE removing canonical
                // `history.json` so recovery evidence survives even a transient cleanup unlink failure (A-S3-28, N-S3-R8-01).
                var preClearOutcome: SwapResolutionOutcome?
                if let bytes = try? readRegularFile(dirFD: devFD, name: "history.json", label: "history.json", maxBytes: Self.maxJSONFileBytes) {
                    let preHex = Self.digestHex(SHA256.hash(data: bytes))
                    preClearOutcome = try resolveOwnedSwapsForLiveCanonical(
                        in: devFD, forFileName: "history.json", dirValidationURL: url, protectionURL: url,
                        label: "history.json", liveCanonicalHex: preHex,
                        unlinkPromoted: false
                    )
                } else {
                    try ensureOwnedResidueSyncedBeforeExplicitClear(
                        in: devFD,
                        forFileName: "history.json",
                        dirURL: url.deletingLastPathComponent().standardizedFileURL,
                        label: "history.json"
                    )
                }
                let preClearConflict = preClearOutcome?.primaryError
                // Abort BEFORE canonical deletion whenever ANY retryable swap resolution remains unresolved
                // (even alongside a tampered sibling integrity failure) so legitimate `.swap.tmp` is never
                // orphaned and falsely sealed as a conflict, while preserving genuine protection (A-S3-46, A-S3-51, N-S3-R14-01).
                if let outcome = preClearOutcome, outcome.hasRetryableUnresolved {
                    throw outcome.primaryError ?? .writeFailed(file: "history.json", reason: "swap staging resolution deferred")
                }
                if let preClearConflict, !preClearConflict.isIntegrityFailure {
                    throw preClearConflict
                }
                try removeFileExplicitly(dirFD: devFD, fileName: "history.json", url: url, label: "history.json")
                protectedFiles[url] = (preClearConflict?.isIntegrityFailure == true) ? preClearConflict : nil
                // Re-bump generation inside queue.sync AFTER canonical clear succeeds and BEFORE staging cleanup
                // so any sweep that was already in flight on `queue` is unconditionally filtered out (N-S3-R5-01).
                _ = bumpGeneration(for: kind)
                do {
                    try cleanupOwnedStagingFiles(
                        in: devFD, forFileName: "history.json", dirValidationURL: url, protectionURL: url, label: "history.json"
                    )
                    return preClearConflict?.localizedDescription
                } catch {
                    // Canonical clear already succeeded; return staging warning/conflict without failing clear (A-S3-23).
                    return preClearConflict?.localizedDescription ?? error.localizedDescription
                }
            } else {
                trustedState[url] = .absent
                protectedFiles[url] = nil
                _ = bumpGeneration(for: kind)
                return nil
            }
        }
    }

    func loadBatterySync(deviceID: String) throws -> BatteryStoreFile {
        try queue.sync {
            let url = batteryURL(for: deviceID)
            if let error = protectedFiles[url] { throw error }
            let devFD: Int32
            do {
                devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "battery.json", forWrite: false)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: url)
                throw error
            }
            guard devFD >= 0 else {
                try failIfTrustedExternallyRemoved(url: url, label: "battery.json")
                if trustedState[url] == nil { trustedState[url] = .absent }
                return BatteryStoreFile()
            }
            defer { close(devFD) }
            return try readVersionedJSON(dirFD: devFD, fileName: "battery.json", url: url, label: "battery.json") {
                try BloodMetricsBridge.decodeBatteryJSON($0, label: "battery.json", supportedVersion: BatteryStoreFile.currentSchemaVersion)
            } ?? BatteryStoreFile()
        }
    }

    func saveBatterySync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64?) throws -> String? {
        try queue.sync {
            try writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: false, anchoredDirFD: nil)
        }
    }

    func persistBatterySync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) throws -> String? {
        beforeSyncPersistHook?(batteryURL(for: deviceID))
        return try queue.sync {
            try writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty, anchoredDirFD: nil)
        }
    }

    func persistBatteryAsync(_ battery: BatteryStoreFile, deviceID: String, expectedGeneration: UInt64, removeIfEmpty: Bool) async -> (MetricsStoreError?, String?) {
        await withCheckedContinuation { continuation in
            queue.async {
                do {
                    let warning = try self.writeBatteryLocked(battery, deviceID: deviceID, expectedGeneration: expectedGeneration, removeIfEmpty: removeIfEmpty, anchoredDirFD: nil)
                    continuation.resume(returning: (nil, warning))
                } catch let error as MetricsStoreError {
                    continuation.resume(returning: (error, nil))
                } catch {
                    continuation.resume(returning: (MetricsStoreError.writeFailed(file: "battery.json", reason: error.localizedDescription), nil))
                }
            }
        }
    }

    func removeBatterySync(deviceID: String) throws -> String? {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        beforeRemoveSyncQueueHook?(kind)
        return try queue.sync {
            let url = batteryURL(for: deviceID)
            let devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "battery.json", forWrite: true)
            if devFD >= 0 {
                defer { close(devFD) }
                // Durably promote verified `.swap.tmp` files to `.owned.tmp` BEFORE removing canonical
                // `battery.json` so recovery evidence survives even a transient cleanup unlink failure (A-S3-28, N-S3-R8-01).
                var preClearOutcome: SwapResolutionOutcome?
                if let bytes = try? readRegularFile(dirFD: devFD, name: "battery.json", label: "battery.json", maxBytes: Self.maxJSONFileBytes) {
                    let preHex = Self.digestHex(SHA256.hash(data: bytes))
                    preClearOutcome = try resolveOwnedSwapsForLiveCanonical(
                        in: devFD, forFileName: "battery.json", dirValidationURL: url, protectionURL: url,
                        label: "battery.json", liveCanonicalHex: preHex,
                        unlinkPromoted: false
                    )
                } else {
                    try ensureOwnedResidueSyncedBeforeExplicitClear(
                        in: devFD,
                        forFileName: "battery.json",
                        dirURL: url.deletingLastPathComponent().standardizedFileURL,
                        label: "battery.json"
                    )
                }
                let preClearConflict = preClearOutcome?.primaryError
                // Abort BEFORE canonical deletion whenever ANY retryable swap resolution remains unresolved
                // (even alongside a tampered sibling integrity failure) so legitimate `.swap.tmp` is never
                // orphaned and falsely sealed as a conflict, while preserving genuine protection (A-S3-46, A-S3-51, N-S3-R14-01).
                if let outcome = preClearOutcome, outcome.hasRetryableUnresolved {
                    throw outcome.primaryError ?? .writeFailed(file: "battery.json", reason: "swap staging resolution deferred")
                }
                if let preClearConflict, !preClearConflict.isIntegrityFailure {
                    throw preClearConflict
                }
                try removeFileExplicitly(dirFD: devFD, fileName: "battery.json", url: url, label: "battery.json")
                protectedFiles[url] = (preClearConflict?.isIntegrityFailure == true) ? preClearConflict : nil
                // Re-bump generation inside queue.sync AFTER canonical clear succeeds and BEFORE staging cleanup
                // so any sweep that was already in flight on `queue` is unconditionally filtered out (N-S3-R5-01).
                _ = bumpGeneration(for: kind)
                do {
                    try cleanupOwnedStagingFiles(
                        in: devFD, forFileName: "battery.json", dirValidationURL: url, protectionURL: url, label: "battery.json"
                    )
                    return preClearConflict?.localizedDescription
                } catch {
                    // Canonical clear already succeeded; return staging warning/conflict without failing clear (A-S3-23).
                    return preClearConflict?.localizedDescription ?? error.localizedDescription
                }
            } else {
                trustedState[url] = .absent
                protectedFiles[url] = nil
                _ = bumpGeneration(for: kind)
                return nil
            }
        }
    }

    // MARK: - Background Retention (Descriptor-Anchored, Fail-Closed on Bridge/Removal, Retryable on Write Error)

    private func checkTrustedIndexDuringSweep(baseFD: Int32?, errors: inout [RetentionDiskSweepError]) {
        if let err = protectedFiles[indexURL] {
            errors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: err.localizedDescription))
            return
        }
        guard let baseFD else {
            do {
                try failIfTrustedExternallyRemoved(url: indexURL, label: "index.json")
            } catch {
                errors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: error.localizedDescription))
            }
            return
        }
        do {
            guard let held = try openRegularFileHeldFD(dirFD: baseFD, name: "index.json", label: "index.json", maxBytes: Self.maxJSONFileBytes) else {
                try revalidateDirectoryChain(dirFD: baseFD, forFileURL: indexURL, label: "index.json")
                try failIfTrustedExternallyRemoved(url: indexURL, label: "index.json")
                return
            }
            defer { close(held.fd) }
            let diskDigest = SHA256.hash(data: held.data)
            if let existing = trustedState[indexURL], existing != .digest(diskDigest) {
                let err = classifyExternalReplacement(held.data, label: "index.json")
                protectedFiles[indexURL] = err
                errors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: err.localizedDescription))
                return
            }
            afterReadDecodeHook?(indexURL)
            try verifyHeldCanonicalReadStillIntact(dirFD: baseFD, fileName: "index.json", held: held, url: indexURL, label: "index.json")
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: indexURL)
            errors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: error.localizedDescription))
        } catch {
            errors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: error.localizedDescription))
        }
    }

    private func detectMissingTrustedDeviceFiles(visitedDeviceIDs: Set<String>, errors: inout [RetentionDiskSweepError]) {
        for (url, state) in trustedState {
            guard case .digest = state else { continue }
            guard url != indexURL else { continue }
            let devID = url.deletingLastPathComponent().lastPathComponent
            guard !visitedDeviceIDs.contains(devID) else { continue }
            let label = url.lastPathComponent
            let kind: MetricsDataKind = label == "history.json" ? .history(deviceID: devID) : .battery(deviceID: devID)
            let gen = currentGeneration(for: kind)
            let err = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
            protectedFiles[url] = err
            errors.append(RetentionDiskSweepError(kind: kind, generation: gen, message: err.localizedDescription))
        }
    }

    func pruneFilesOnDisk(
        relativeTo now: Date,
        calendar: Calendar,
        batteryRetentionDays: Int
    ) async -> RetentionDiskSweepResult {
        await withCheckedContinuation { continuation in
            queue.async {
                var result = RetentionDiskSweepResult()
                defer { continuation.resume(returning: result) }
                var visitedDevices: Set<String> = []
                do {
                    let baseFD = try self.openDirectoryAnchored(self.baseDirectory, createIfMissing: false, label: "Metrics", forWrite: false)
                    guard baseFD >= 0 else {
                        self.checkTrustedIndexDuringSweep(baseFD: nil, errors: &result.fileErrors)
                        self.detectMissingTrustedDeviceFiles(visitedDeviceIDs: visitedDevices, errors: &result.fileErrors)
                        return
                    }
                    defer { close(baseFD) }

                    // Recover/verify owned base staging files BEFORE index check so any modified staging conflict
                    // protects `index.json` first (A-S3-04, A-S3-19, A-S3-20, N-S3-R8-02).
                    do {
                        try self.cleanupOwnedStagingFiles(in: baseFD, forFileName: "index.json", dirValidationURL: self.indexURL, protectionURL: self.indexURL, label: "index.json")
                        try self.cleanupOwnedStagingFiles(in: baseFD, forFileName: "salt.key", dirValidationURL: self.saltURL, protectionURL: nil, label: "salt.key")
                    } catch {
                        result.fileErrors.append(RetentionDiskSweepError(kind: .index, generation: nil, message: error.localizedDescription))
                    }
                    self.checkTrustedIndexDuringSweep(baseFD: baseFD, errors: &result.fileErrors)

                    let devicesFD: Int32
                    do {
                        devicesFD = try self.openSubdirFD(
                            parentFD: baseFD, parentURL: self.baseDirectory, name: "devices",
                            createIfMissing: false, label: "devices", forWrite: false
                        )
                    } catch let error as MetricsStoreError {
                        // Integrity failure opening `devices/` scopes protection strictly to the devices subtree,
                        // leaving an independently verified healthy `index.json` writable (A-S3-04) and tagging
                        // every known affected device file with its captured generation while preserving unresolved
                        // subtree failures when no device files are known (A-S3-05).
                        var taggedAny = false
                        if error.isIntegrityFailure {
                            for (url, state) in self.trustedState where url != self.indexURL {
                                if case .digest = state {
                                    self.protectedFiles[url] = error
                                    let devID = url.deletingLastPathComponent().lastPathComponent
                                    let kind: MetricsDataKind = url.lastPathComponent == "history.json"
                                        ? .history(deviceID: devID)
                                        : .battery(deviceID: devID)
                                    let gen = self.currentGeneration(for: kind)
                                    result.fileErrors.append(RetentionDiskSweepError(kind: kind, generation: gen, message: error.localizedDescription))
                                    taggedAny = true
                                }
                            }
                        }
                        if !taggedAny {
                            result.fileErrors.append(RetentionDiskSweepError(kind: nil, generation: nil, message: error.localizedDescription))
                        }
                        return
                    }
                    guard devicesFD >= 0 else {
                        self.detectMissingTrustedDeviceFiles(visitedDeviceIDs: visitedDevices, errors: &result.fileErrors)
                        return
                    }
                    defer { close(devicesFD) }

                    let deviceIDs: [String]
                    do {
                        deviceIDs = try self.readDirectoryEntries(in: devicesFD, dirURL: self.devicesRootURL, label: "devices")
                            .filter { !$0.isEmpty && !$0.hasPrefix(".") }
                    } catch {
                        // Incomplete device enumeration: surface retryable error and skip missing-file inference (A-S3-39).
                        result.fileErrors.append(RetentionDiskSweepError(kind: nil, generation: nil, message: error.localizedDescription))
                        return
                    }

                    for id in deviceIDs {
                        let histKind = MetricsDataKind.history(deviceID: id)
                        let batKind = MetricsDataKind.battery(deviceID: id)
                        let preOpenHistGen = self.currentGeneration(for: histKind)
                        let preOpenBatGen = self.currentGeneration(for: batKind)
                        do {
                            let devFD = try self.openSubdirFD(
                                parentFD: devicesFD, parentURL: self.devicesRootURL, name: id,
                                createIfMissing: false, label: id, forWrite: false
                            )
                            guard devFD >= 0 else { continue }
                            defer { close(devFD) }
                            visitedDevices.insert(id)

                            let histURL = self.historyURL(for: id)
                            let histGen = self.currentGeneration(for: histKind)
                            try self.revalidateDirectoryChain(dirFD: devFD, forFileURL: histURL, label: "history.json")
                            // Verify/recover owned staging files BEFORE pruning so a modified `.owned.tmp`
                            // protects `history.json` before any retention write occurs (A-S3-19, A-S3-20, A-S3-39).
                            var histCleanupOK = false
                            do {
                                try self.cleanupOwnedStagingFiles(in: devFD, forFileName: "history.json", dirValidationURL: histURL, protectionURL: histURL, label: "history.json")
                                histCleanupOK = true
                            } catch {
                                result.fileErrors.append(RetentionDiskSweepError(kind: histKind, generation: histGen, message: error.localizedDescription))
                            }
                            if histCleanupOK {
                                self.pruneFile(
                                    dirFD: devFD,
                                    fileName: "history.json",
                                    url: histURL,
                                    kind: histKind,
                                    generation: histGen,
                                    label: "history.json",
                                    errors: &result.fileErrors,
                                    decode: {
                                        try BloodMetricsBridge.decodeHistoryJSON($0, label: "history.json", supportedVersion: HistoryStoreFile.currentSchemaVersion)
                                    },
                                    update: { file in
                                        let (kept, changed) = try MetricsStore.pruneHistoryFileChecked(file, relativeTo: now, calendar: calendar)
                                        if changed {
                                            try self.revalidateDirectoryChain(dirFD: devFD, forFileURL: histURL, label: "history.json")
                                            // Enforce 0o700 on all reused sweep descriptors BEFORE mutating (A-S3-06, A-S3-34).
                                            try self.performFchmod(baseFD, mode: 0o700, label: "Metrics")
                                            try self.performFchmod(devicesFD, mode: 0o700, label: "devices")
                                            try self.performFchmod(devFD, mode: 0o700, label: id)
                                            return try self.writeHistoryLocked(kept, deviceID: id, expectedGeneration: histGen, removeIfEmpty: true, anchoredDirFD: devFD)
                                        }
                                        return nil
                                    }
                                )
                            }

                            self.beforeSweepDeviceBatteryHook?(id)
                            let batURL = self.batteryURL(for: id)
                            let batGen = self.currentGeneration(for: batKind)
                            self.onSweepBatteryGenCapturedHook?(id, batGen)
                            // Revalidate live directory chain + exact on-disk spelling right before battery cleanup,
                            // initial trust registration, and retention `fchmod`/mutation (A-S3-34).
                            try self.revalidateDirectoryChain(dirFD: devFD, forFileURL: batURL, label: "battery.json")
                            var batCleanupOK = false
                            do {
                                try self.cleanupOwnedStagingFiles(in: devFD, forFileName: "battery.json", dirValidationURL: batURL, protectionURL: batURL, label: "battery.json")
                                batCleanupOK = true
                            } catch {
                                result.fileErrors.append(RetentionDiskSweepError(kind: batKind, generation: batGen, message: error.localizedDescription))
                            }
                            if batCleanupOK {
                                self.pruneFile(
                                    dirFD: devFD,
                                    fileName: "battery.json",
                                    url: batURL,
                                    kind: batKind,
                                    generation: batGen,
                                    label: "battery.json",
                                    errors: &result.fileErrors,
                                    decode: {
                                        try BloodMetricsBridge.decodeBatteryJSON($0, label: "battery.json", supportedVersion: BatteryStoreFile.currentSchemaVersion)
                                    },
                                    update: { file in
                                        let (kept, changed) = try MetricsStore.pruneBatteryFileChecked(file, retentionDays: batteryRetentionDays, relativeTo: now)
                                        if changed {
                                            try self.revalidateDirectoryChain(dirFD: devFD, forFileURL: batURL, label: "battery.json")
                                            // Enforce 0o700 on all reused sweep descriptors BEFORE mutating (A-S3-06, A-S3-34).
                                            try self.performFchmod(baseFD, mode: 0o700, label: "Metrics")
                                            try self.performFchmod(devicesFD, mode: 0o700, label: "devices")
                                            try self.performFchmod(devFD, mode: 0o700, label: id)
                                            return try self.writeBatteryLocked(kept, deviceID: id, expectedGeneration: batGen, removeIfEmpty: true, anchoredDirFD: devFD)
                                        }
                                        return nil
                                    }
                                )
                            }
                        } catch let error as MetricsStoreError {
                            visitedDevices.insert(id)
                            self.recordIfIntegrity(error, url: self.historyURL(for: id))
                            self.recordIfIntegrity(error, url: self.batteryURL(for: id))
                            // Tag device-directory errors with BOTH affected kinds and captured generations (A-S3-05).
                            result.fileErrors.append(RetentionDiskSweepError(kind: histKind, generation: preOpenHistGen, message: error.localizedDescription))
                            result.fileErrors.append(RetentionDiskSweepError(kind: batKind, generation: preOpenBatGen, message: error.localizedDescription))
                        } catch {
                            visitedDevices.insert(id)
                            result.fileErrors.append(RetentionDiskSweepError(kind: histKind, generation: preOpenHistGen, message: error.localizedDescription))
                            result.fileErrors.append(RetentionDiskSweepError(kind: batKind, generation: preOpenBatGen, message: error.localizedDescription))
                        }
                    }
                    self.detectMissingTrustedDeviceFiles(visitedDeviceIDs: visitedDevices, errors: &result.fileErrors)
                } catch let error as MetricsStoreError {
                    if error.isIntegrityFailure {
                        for (url, state) in self.trustedState {
                            if case .digest = state {
                                self.protectedFiles[url] = error
                            }
                        }
                    }
                    result.fileErrors.append(RetentionDiskSweepError(kind: nil, generation: nil, message: error.localizedDescription))
                } catch {
                    result.fileErrors.append(RetentionDiskSweepError(kind: nil, generation: nil, message: error.localizedDescription))
                }
            }
        }
    }

    /// Reads, verifies trust BEFORE updating `trustedState`, prunes via throwing Blood checks,
    /// and advances trust ONLY on verified internal commits. Retryable write or bridge errors
    /// leave `protectedFiles` untouched and `trustedState` intact (A-S3-01, A-S3-05).
    private func pruneFile<T>(
        dirFD: Int32,
        fileName: String,
        url: URL,
        kind: MetricsDataKind,
        generation: UInt64,
        label: String,
        errors: inout [RetentionDiskSweepError],
        decode: (Data) throws -> T,
        update: (T) throws -> String?
    ) {
        if let err = protectedFiles[url] {
            errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: err.localizedDescription))
            return
        }
        do {
            try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
            guard let held = try openRegularFileHeldFD(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) else {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                try failIfTrustedExternallyRemoved(url: url, label: label)
                return
            }
            defer { close(held.fd) }
            let diskDigest = SHA256.hash(data: held.data)
            if let existing = trustedState[url], existing != .digest(diskDigest) {
                let err = classifyExternalReplacement(held.data, label: label)
                protectedFiles[url] = err
                errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: err.localizedDescription))
                return
            }
            let decoded: T
            do {
                decoded = try decode(held.data)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: url)
                errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: error.localizedDescription))
                return
            }
            afterReadDecodeHook?(url)
            try verifyHeldCanonicalReadStillIntact(dirFD: dirFD, fileName: fileName, held: held, url: url, label: label)
            if trustedState[url] == nil {
                trustedState[url] = .digest(diskDigest)
            }
            if let warning = try update(decoded) {
                errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: warning))
            }
        } catch let error as MetricsStoreError {
            // Only integrity failures poison `protectedFiles`; transient `.writeFailed` remains retryable (A-S3-05).
            recordIfIntegrity(error, url: url)
            errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: error.localizedDescription))
        } catch {
            // Transient Blood filter/prune errors never mark the file corrupt or mutate trust (A-S3-01).
            errors.append(RetentionDiskSweepError(kind: kind, generation: generation, message: error.localizedDescription))
        }
    }

    private func writeHistoryLocked(
        _ history: HistoryStoreFile,
        deviceID: String,
        expectedGeneration: UInt64?,
        removeIfEmpty: Bool,
        anchoredDirFD: Int32?
    ) throws -> String? {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        if let expectedGeneration, expectedGeneration != currentGeneration(for: kind) {
            return nil
        }
        let url = historyURL(for: deviceID)
        if let error = protectedFiles[url] { throw error }

        if removeIfEmpty && history.buckets.isEmpty {
            if let anchoredDirFD {
                return try atomicPrivateRemove(dirFD: anchoredDirFD, fileName: "history.json", url: url, label: "history.json")
            }
            let devFD: Int32
            do {
                devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "history.json", forWrite: true)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: url)
                throw error
            }
            guard devFD >= 0 else {
                try failIfTrustedExternallyRemoved(url: url, label: "history.json")
                if trustedState[url] == nil { trustedState[url] = .absent }
                return nil
            }
            defer { close(devFD) }
            return try atomicPrivateRemove(dirFD: devFD, fileName: "history.json", url: url, label: "history.json")
        }

        let data = try BloodMetricsBridge.encodeHistoryJSON(history, label: "history.json")
        if let anchoredDirFD {
            do {
                return try atomicPrivateWrite(data, dirFD: anchoredDirFD, fileName: "history.json", url: url, label: "history.json")
            } catch let wrapped as CommittedWithStagingConflict {
                throw wrapped.underlying
            }
        }
        let devFD: Int32
        do {
            devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: true, label: "history.json", forWrite: true)
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: url)
            throw error
        }
        defer { close(devFD) }
        do {
            return try atomicPrivateWrite(data, dirFD: devFD, fileName: "history.json", url: url, label: "history.json")
        } catch let wrapped as CommittedWithStagingConflict {
            throw wrapped.underlying
        }
    }

    private func writeBatteryLocked(
        _ battery: BatteryStoreFile,
        deviceID: String,
        expectedGeneration: UInt64?,
        removeIfEmpty: Bool,
        anchoredDirFD: Int32?
    ) throws -> String? {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        if let expectedGeneration, expectedGeneration != currentGeneration(for: kind) {
            return nil
        }
        let url = batteryURL(for: deviceID)
        if let error = protectedFiles[url] { throw error }

        if removeIfEmpty && battery.segments.isEmpty && battery.lastReading == nil {
            if let anchoredDirFD {
                return try atomicPrivateRemove(dirFD: anchoredDirFD, fileName: "battery.json", url: url, label: "battery.json")
            }
            let devFD: Int32
            do {
                devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: false, label: "battery.json", forWrite: true)
            } catch let error as MetricsStoreError {
                recordIfIntegrity(error, url: url)
                throw error
            }
            guard devFD >= 0 else {
                try failIfTrustedExternallyRemoved(url: url, label: "battery.json")
                if trustedState[url] == nil { trustedState[url] = .absent }
                return nil
            }
            defer { close(devFD) }
            return try atomicPrivateRemove(dirFD: devFD, fileName: "battery.json", url: url, label: "battery.json")
        }

        let data = try BloodMetricsBridge.encodeBatteryJSON(battery, label: "battery.json")
        if let anchoredDirFD {
            do {
                return try atomicPrivateWrite(data, dirFD: anchoredDirFD, fileName: "battery.json", url: url, label: "battery.json")
            } catch let wrapped as CommittedWithStagingConflict {
                throw wrapped.underlying
            }
        }
        let devFD: Int32
        do {
            devFD = try openDeviceDirectoryFD(deviceID: deviceID, createIfMissing: true, label: "battery.json", forWrite: true)
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: url)
            throw error
        }
        defer { close(devFD) }
        do {
            return try atomicPrivateWrite(data, dirFD: devFD, fileName: "battery.json", url: url, label: "battery.json")
        } catch let wrapped as CommittedWithStagingConflict {
            throw wrapped.underlying
        }
    }

    /// Explicit user-requested clear (removes even protected/corrupt files, matching v0.3.0 recovery).
    /// Revalidates the canonical directory chain right before deletion and confirms canonical absence
    /// afterward so a moved device directory cannot be silently unlinked while canonical data survives (A-S3-32).
    private func removeFileExplicitly(dirFD: Int32, fileName: String, url: URL, label: String) throws {
        beforeExplicitRemoveHook?(url)
        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
        if unlinkat(dirFD, fileName, 0) != 0 && errno != ENOENT {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
        _ = fsync(dirFD)
        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
        var st = stat()
        if fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
            throw MetricsStoreError.unreadableFile(
                file: label,
                reason: "canonical file still present or unreadable after clear; clear did not complete"
            )
        }
        trustedState[url] = .absent
    }

    /// Verifies that a held read descriptor (`held.fd`), live canonical entry `fileName`, and directory
    /// chain remain unchanged after decoding/hashing BEFORE registering trust or returning decoded data,
    /// preserving legacy file-mode and hard-link compatibility (A-S3-83).
    private func verifyHeldCanonicalReadStillIntact(
        dirFD: Int32,
        fileName: String,
        held: (fd: Int32, data: Data, statInfo: stat),
        url: URL,
        label: String
    ) throws {
        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
        var postFD = stat()
        let fdMatches = fstat(held.fd, &postFD) == 0
            && postFD.st_dev == held.statInfo.st_dev
            && postFD.st_ino == held.statInfo.st_ino
            && (postFD.st_mode & S_IFMT) == S_IFREG
            && postFD.st_uid == geteuid()
            && postFD.st_mode == held.statInfo.st_mode
            && postFD.st_nlink == held.statInfo.st_nlink
            && postFD.st_size == Int64(held.data.count)
            && Self.sameTimespec(postFD.st_mtimespec, held.statInfo.st_mtimespec)
            && Self.sameTimespec(postFD.st_ctimespec, held.statInfo.st_ctimespec)
        let entryMatches = fdMatches && verifyCanonicalStatUnchangedFast(
            dirFD: dirFD,
            fileName: fileName,
            expectedStat: held.statInfo,
            requirePrivateMode: false,
            requireSingleLink: false,
            dirValidationURL: url,
            label: label
        )
        guard entryMatches else {
            let err: MetricsStoreError
            do {
                if let live = try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) {
                    err = classifyExternalReplacement(live, label: label)
                } else {
                    err = .unreadableFile(file: label, reason: "file was removed externally during read; existing state was preserved")
                }
            } catch let readErr as MetricsStoreError {
                err = readErr
            }
            protectedFiles[url] = err
            throw err
        }
    }

    private func readVersionedJSON<T>(
        dirFD: Int32,
        fileName: String,
        url: URL,
        label: String,
        decode: (Data) throws -> T
    ) throws -> T? {
        if let error = protectedFiles[url] { throw error }
        do {
            guard let held = try openRegularFileHeldFD(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) else {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                try failIfTrustedExternallyRemoved(url: url, label: label)
                if trustedState[url] == nil { trustedState[url] = .absent }
                return nil
            }
            defer { close(held.fd) }
            let diskDigest = SHA256.hash(data: held.data)
            if let existing = trustedState[url], existing != .digest(diskDigest) {
                let err = classifyExternalReplacement(held.data, label: label)
                protectedFiles[url] = err
                throw err
            }
            let file = try decode(held.data)
            afterReadDecodeHook?(url)
            try verifyHeldCanonicalReadStillIntact(dirFD: dirFD, fileName: fileName, held: held, url: url, label: label)
            if trustedState[url] == nil {
                trustedState[url] = .digest(diskDigest)
            }
            return file
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: url)
            throw error
        }
    }

    private func classifyExternalReplacement(_ data: Data, label: String) -> MetricsStoreError {
        do {
            switch label {
            case "history.json":
                _ = try BloodMetricsBridge.decodeHistoryJSON(data, label: label, supportedVersion: HistoryStoreFile.currentSchemaVersion)
            case "battery.json":
                _ = try BloodMetricsBridge.decodeBatteryJSON(data, label: label, supportedVersion: BatteryStoreFile.currentSchemaVersion)
            case "index.json":
                _ = try BloodMetricsBridge.decodeIndexJSON(data, label: label, supportedVersion: MetricsIndexFile.currentSchemaVersion)
            default:
                return .unreadableFile(file: label, reason: "unknown data type")
            }
            return .unreadableFile(file: label, reason: "file was modified externally; existing data was preserved")
        } catch let error as MetricsStoreError {
            return error
        } catch {
            return .unreadableFile(file: label, reason: error.localizedDescription)
        }
    }

    /// Validates destination immediately before atomic commit and returns the expected trusted digest
    /// (`nil` when destination is confirmed absent and allowed to be created exclusively).
    /// Also rejects multi-link inodes (`st_nlink != 1`) before any swap or permission change (A-S3-40).
    private func validateDestinationForCommit(dirFD: Int32, fileName: String, url: URL, label: String) throws -> (digest: SHA256.Digest, ino: ino_t)? {
        if let error = protectedFiles[url] { throw error }
        do {
            guard let held = try openRegularFileHeldFD(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) else {
                try failIfTrustedExternallyRemoved(url: url, label: label)
                return nil
            }
            defer { close(held.fd) }
            guard held.statInfo.st_nlink == 1 else {
                let err = MetricsStoreError.unreadableFile(
                    file: label,
                    reason: "file has multiple hard links; existing file and permissions were preserved"
                )
                protectedFiles[url] = err
                throw err
            }
            let diskDigest = SHA256.hash(data: held.data)
            if trustedState[url] == .digest(diskDigest) {
                return (diskDigest, held.statInfo.st_ino)
            }
            let err = classifyExternalReplacement(held.data, label: label)
            protectedFiles[url] = err
            throw err
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: url)
            throw error
        }
    }

    /// Writes `data` and calls `fsync(fd)`. Returns `(error, verifiedWrittenBytes)`:
    /// - On partial `write(2)` failure or `.beforeFsync` interruption, `verifiedWrittenBytes` is `nil`
    ///   so error-path cleanup preserves uncertain partial writes instead of unlinking (A-S3-30).
    /// - On `fsync` failure after all bytes were written cleanly, `verifiedWrittenBytes` is `data`
    ///   so cleanup verifies exact contents before unlinking and preserves in-place external modifications.
    private func writeAllAndFsync(data: Data, fd: Int32, interruptStage: StoreInterruptStage? = nil) -> (error: String?, verifiedWrittenBytes: Data?) {
        var writeError: String?
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let targetCount = interruptStage == .beforeFsync ? min(rawBuffer.count, max(1, rawBuffer.count / 2)) : rawBuffer.count
            var remaining = targetCount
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
        if interruptStage == .beforeFsync {
            return ("simulated interruption before fsync", nil)
        }
        if let writeError {
            return (writeError, nil)
        }
        if consumeFsyncFailureHook() {
            return ("simulated fsync failure", data)
        }
        if fsync(fd) != 0 {
            return (String(cString: strerror(errno)), data)
        }
        return (nil, data)
    }

    /// Safely rolls back a conflict-displaced file at `tempName` back to `fileName` (A-S3-02, A-S3-42, N-S3-R13-03).
    /// Golden invariant: `unlinkat(dirFD, tempName, 0)` runs ONLY after verifying that the inode currently
    /// at `tempName` contains our own `newDigest` bytes. Whenever ownership is uncertain (failed live read,
    /// concurrent replacement before swap, or a second external replacement racing between live check and
    /// rollback swap), external bytes are NEVER unlinked.
    /// Returns `(restored: Bool, sealFailure: String?)` so callers propagate conflict-seal failures explicitly
    /// and distinguish clean identical-bytes restoration from failed rollback.
    @discardableResult
    private func rollbackDisplacedFileLocked(
        dirFD: Int32,
        fileName: String,
        tempName: String,
        txID: String,
        newDigest: SHA256.Digest,
        expectedUncommittedIno: ino_t,
        restoredCanonicalHex: String? = nil,
        restoredCanonicalIno: ino_t? = nil,
        revalidateDir: Bool = true,
        label: String,
        url: URL
    ) -> RollbackOutcome {
        func preserveRollbackConflict() -> String? {
            let conflictName = ".\(fileName).\(txID).conflict.stage.tmp"
            return performConflictRename(dirFD: dirFD, from: tempName, to: conflictName)
        }

        let effectiveRestoredHex: String? = restoredCanonicalHex ?? {
            guard let bytes = try? readRegularFile(dirFD: dirFD, name: tempName, label: label, maxBytes: Self.maxJSONFileBytes) else {
                return nil
            }
            return Self.digestHex(SHA256.hash(data: bytes))
        }()

        beforeRollbackCheckHook?(url)
        // Verify canonical `fileName` STILL holds our own uncommitted created inode (`expectedUncommittedIno`),
        // private 0600 mode, single-link ownership, exact `newDigest`, and (when directory was not already moved)
        // canonical directory chain before touching `fileName` so a second writer's replacement (even with
        // identical bytes) is never overwritten (A-S3-68, N-S3-R21-01).
        guard verifyCanonicalHeld(
            dirFD: dirFD,
            fileName: fileName,
            expectedHex: Self.digestHex(newDigest),
            requireValid: false,
            requirePrivateMode: true,
            requireSingleLink: true,
            expectedIno: expectedUncommittedIno,
            disallowedIno: restoredCanonicalIno,
            revalidateDir: revalidateDir,
            dirValidationURL: url,
            label: label,
            maxBytes: Self.maxJSONFileBytes
        ).isValid else {
            // Live destination is unreadable, missing, non-private, hard-linked, moved, or replaced by another inode.
            // Preserve `tempName` permanently as `.conflict.stage.tmp` so no displaced external bytes are ever deleted.
            let sealFailure = preserveRollbackConflict()
            _ = fsync(dirFD)
            return RollbackOutcome(restored: false, sealFailure: sealFailure, cleanupError: nil, cleanupWarning: nil)
        }

        beforeRollbackSwapHook?(url)
        // Bind the restored canonical inode (caller-validated `expectedTarget.ino` when rolling back
        // our original target, or the live inode at `tempName` about to be swapped back to `fileName`)
        // so rollback cleanup, reverse-swap validation, and reopened recovery reject late replacements (A-S3-62, A-S3-73).
        var preRollbackTempStat = stat()
        let preTempOK = fstatat(dirFD, tempName, &preRollbackTempStat, AT_SYMLINK_NOFOLLOW) == 0
            && (preRollbackTempStat.st_mode & S_IFMT) == S_IFREG
        let tempDev: dev_t? = preTempOK ? preRollbackTempStat.st_dev : nil
        let tempIno: ino_t? = preTempOK ? preRollbackTempStat.st_ino : nil
        if let expectedRestoredIno = restoredCanonicalIno, (!preTempOK || tempIno != expectedRestoredIno) {
            let sealFailure = preserveRollbackConflict()
            _ = fsync(dirFD)
            let err = Self.enrichConflictSealError(
                .unreadableFile(file: label, reason: "displaced staging file identity changed before rollback swap; existing state was preserved"),
                sealFailure: sealFailure, label: label
            )
            protectedFiles[url] = err
            return RollbackOutcome(restored: false, sealFailure: sealFailure, cleanupError: err, cleanupWarning: nil)
        }
        let restoredIno: ino_t? = restoredCanonicalIno ?? tempIno
        guard renameatx_np(dirFD, tempName, dirFD, fileName, UInt32(RENAME_SWAP)) == 0 else {
            let sealFailure = preserveRollbackConflict()
            _ = fsync(dirFD)
            return RollbackOutcome(restored: false, sealFailure: sealFailure, cleanupError: nil, cleanupWarning: nil)
        }

        // Bind BOTH the rollback-displaced object at `tempName` AND the post-swap canonical stat at `fileName`
        // IMMEDIATELY at the swap boundary (before post-swap hooks) so we establish whether `RENAME_SWAP`
        // displaced our own `expectedUncommittedIno` or a racing canonical replacement AND detect any in-place
        // edit to the restored canonical file before reversing a racing swap (A-S3-73, A-S3-80).
        var postSwapCanonStat = stat()
        let postSwapCanonOK = fstatat(dirFD, fileName, &postSwapCanonStat, AT_SYMLINK_NOFOLLOW) == 0
            && (postSwapCanonStat.st_mode & S_IFMT) == S_IFREG
        let swapBoundaryRead: Result<(fd: Int32, data: Data, statInfo: stat)?, MetricsStoreError>
        do {
            swapBoundaryRead = .success(try openRegularFileHeldFD(dirFD: dirFD, name: tempName, label: label, maxBytes: Self.maxJSONFileBytes))
        } catch let error as MetricsStoreError {
            swapBoundaryRead = .failure(error)
        } catch {
            swapBoundaryRead = .failure(.unreadableFile(file: label, reason: error.localizedDescription))
        }

        var restored = true
        var sealFailure: String? = nil
        var cleanupError: MetricsStoreError? = nil
        var cleanupWarning: String? = nil
        switch swapBoundaryRead {
        case .success(let boundaryHeld?):
            defer { close(boundaryHeld.fd) }
            if boundaryHeld.statInfo.st_ino == expectedUncommittedIno && SHA256.hash(data: boundaryHeld.data) == newDigest {
                // Confirmed clean rollback swap: original canonical was restored to `fileName` and our own
                // `expectedUncommittedIno` landed at `tempName`. Never run a second swap in this branch!
                beforePostRollbackReadHook?(url.deletingLastPathComponent().appendingPathComponent(tempName))
                if let reqHex = effectiveRestoredHex, let reqIno = restoredIno {
                    let newDigestHex = Self.digestHex(newDigest)
                    let rollbackName = ".\(fileName).\(txID).\(reqHex).\(newDigestHex).i\(reqIno).s\(expectedUncommittedIno).rollback.tmp"
                    // Verify `tempName` still refers to `boundaryHeld.fd` (`expectedUncommittedIno`) with
                    // unchanged private single-link metadata and exact `newDigest` BEFORE re-tagging as `.rollback.tmp`
                    // (A-S3-57, A-S3-62, A-S3-73).
                    var preTagFD = stat()
                    var preTagEntry = stat()
                    let preTagFDOK = fstat(boundaryHeld.fd, &preTagFD) == 0
                    let preTagEntryOK = fstatat(dirFD, tempName, &preTagEntry, AT_SYMLINK_NOFOLLOW) == 0
                    let tagSameInode = preTagFDOK && preTagEntryOK
                        && preTagFD.st_dev == preTagEntry.st_dev
                        && preTagFD.st_ino == preTagEntry.st_ino
                        && preTagFD.st_ino == expectedUncommittedIno
                        && (preTagFD.st_mode & S_IFMT) == S_IFREG
                        && preTagFD.st_uid == geteuid()
                        && (preTagFD.st_mode & 0o077) == 0
                        && preTagFD.st_nlink == 1
                        && preTagFD.st_size == boundaryHeld.statInfo.st_size
                        && Self.sameTimespec(preTagFD.st_mtimespec, boundaryHeld.statInfo.st_mtimespec)
                        && Self.sameTimespec(preTagFD.st_ctimespec, boundaryHeld.statInfo.st_ctimespec)
                    if !tagSameInode {
                        restored = false
                        // Preserve the restored canonical file untouched and durably seal any foreign or
                        // modified residue at `tempName` outside automatic cleanup eligibility (A-S3-73, A-S3-71).
                        if preTagEntryOK {
                            if (preTagEntry.st_mode & S_IFMT) == S_IFREG && preTagEntry.st_uid == geteuid() {
                                sealFailure = sealStagingEntryToConflict(
                                    dirFD: dirFD, name: tempName, expectedObservedStat: preTagEntry,
                                    fileName: fileName, txID: txID, dirValidationURL: url,
                                    revalidateDir: revalidateDir, label: label
                                )
                            } else {
                                sealFailure = preserveRollbackConflict()
                            }
                        }
                        let err = Self.enrichConflictSealError(
                            .unreadableFile(
                                file: label,
                                reason: "post-rollback staging object changed, replaced, or disappeared; restored canonical file and staged residue were preserved"
                            ),
                            sealFailure: sealFailure, label: label
                        )
                        cleanupError = err
                        protectedFiles[url] = err
                    } else if renameatx_np(dirFD, tempName, dirFD, rollbackName, UInt32(RENAME_EXCL)) != 0 {
                        let renameErr = errno
                        restored = false
                        sealFailure = preserveRollbackConflict()
                        let err = Self.enrichConflictSealError(
                            .unreadableFile(
                                file: label,
                                reason: "failed to tag rollback residue (\(String(cString: strerror(renameErr)))); staged copy was preserved"
                            ),
                            sealFailure: sealFailure, label: label
                        )
                        cleanupError = err
                        protectedFiles[url] = err
                    } else if let syncErr = performDirFsync(dirFD) {
                        // Do NOT unlink rollback residue if directory synchronization after re-tagging fails;
                        // preserve `.rollback.tmp` intact for retry/recovery and surface retryable warning (A-S3-59).
                        cleanupWarning = "directory synchronization failed after rollback re-tag (\(syncErr)); rollback residue preserved"
                    } else {
                        do {
                            cleanupWarning = try verifyAndUnlinkHeldFD(
                                dirFD: dirFD,
                                name: rollbackName,
                                fd: boundaryHeld.fd,
                                expectedDigestHex: newDigestHex,
                                expectedIno: expectedUncommittedIno,
                                fileName: fileName,
                                txID: txID,
                                dirValidationURL: url,
                                protectionURL: url,
                                label: label,
                                maxBytes: Self.maxJSONFileBytes,
                                revalidateDir: true,
                                requiredCanonical: RequiredCanonicalSpec(
                                    fileName: fileName, expectedHex: reqHex,
                                    requireValid: false, requirePrivateMode: false, requireSingleLink: true,
                                    expectedIno: reqIno
                                )
                            )
                        } catch let err as MetricsStoreError {
                            restored = false
                            cleanupError = err
                            protectedFiles[url] = err
                        } catch {
                            restored = false
                            let err = MetricsStoreError.unreadableFile(file: label, reason: error.localizedDescription)
                            cleanupError = err
                            protectedFiles[url] = err
                        }
                    }
                } else {
                    restored = false
                    sealFailure = preserveRollbackConflict()
                    let err = Self.enrichConflictSealError(
                        .unreadableFile(file: label, reason: "restored canonical digest was unavailable during rollback cleanup; staged copy was preserved"),
                        sealFailure: sealFailure, label: label
                    )
                    cleanupError = err
                    protectedFiles[url] = err
                }
            } else {
                // Confirmed racing canonical replacement displaced at the swap boundary (different bytes OR
                // distinct inode with identical bytes). Reverse the swap ONLY while BOTH canonical and temp
                // identities still match and the directory remains valid, checking the reverse swap's return
                // value explicitly (A-S3-02, A-S3-68, N-S3-R21-01, A-S3-73).
                beforePostRollbackReadHook?(url.deletingLastPathComponent().appendingPathComponent(tempName))
                restored = false
                let dirValid: Bool
                if revalidateDir {
                    dirValid = (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)) != nil
                } else {
                    dirValid = true
                }
                var curTempStat = stat()
                var curRacingFDStat = stat()
                // Require BOTH canonical (exact inode, unchanged contents, AND stable post-swap metadata)
                // AND racing temp (exact inode + stable metadata) to match before reversing so a newer
                // in-place edit on canonical is NEVER superseded by an older racing replacement (A-S3-73, A-S3-80).
                let canReverseSwap: Bool = {
                    guard dirValid,
                          postSwapCanonOK,
                          let expectedRestoredIno = restoredIno,
                          let expectedRestoredHex = effectiveRestoredHex,
                          postSwapCanonStat.st_ino == expectedRestoredIno,
                          (tempDev == nil || postSwapCanonStat.st_dev == tempDev!),
                          let canonHeld = (try? openRegularFileHeldFD(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes)) ?? nil else {
                        return false
                    }
                    defer { close(canonHeld.fd) }
                    guard canonHeld.statInfo.st_dev == postSwapCanonStat.st_dev,
                          canonHeld.statInfo.st_ino == expectedRestoredIno,
                          (canonHeld.statInfo.st_mode & S_IFMT) == S_IFREG,
                          canonHeld.statInfo.st_mode == postSwapCanonStat.st_mode,
                          canonHeld.statInfo.st_nlink == postSwapCanonStat.st_nlink,
                          canonHeld.statInfo.st_size == postSwapCanonStat.st_size,
                          Self.sameTimespec(canonHeld.statInfo.st_mtimespec, postSwapCanonStat.st_mtimespec),
                          Self.sameTimespec(canonHeld.statInfo.st_ctimespec, postSwapCanonStat.st_ctimespec),
                          Self.digestHex(SHA256.hash(data: canonHeld.data)) == expectedRestoredHex else {
                        return false
                    }
                    var postHashCanonFD = stat()
                    var postHashCanonEntry = stat()
                    guard fstat(canonHeld.fd, &postHashCanonFD) == 0,
                          fstatat(dirFD, fileName, &postHashCanonEntry, AT_SYMLINK_NOFOLLOW) == 0,
                          postHashCanonFD.st_dev == postSwapCanonStat.st_dev,
                          postHashCanonFD.st_ino == expectedRestoredIno,
                          postHashCanonEntry.st_dev == postSwapCanonStat.st_dev,
                          postHashCanonEntry.st_ino == expectedRestoredIno,
                          postHashCanonFD.st_mode == postSwapCanonStat.st_mode,
                          postHashCanonFD.st_nlink == postSwapCanonStat.st_nlink,
                          postHashCanonFD.st_size == postSwapCanonStat.st_size,
                          Self.sameTimespec(postHashCanonFD.st_mtimespec, postSwapCanonStat.st_mtimespec),
                          Self.sameTimespec(postHashCanonFD.st_ctimespec, postSwapCanonStat.st_ctimespec) else {
                        return false
                    }
                    guard fstat(boundaryHeld.fd, &curRacingFDStat) == 0,
                          fstatat(dirFD, tempName, &curTempStat, AT_SYMLINK_NOFOLLOW) == 0,
                          (curTempStat.st_mode & S_IFMT) == S_IFREG,
                          curTempStat.st_dev == boundaryHeld.statInfo.st_dev,
                          curTempStat.st_ino == boundaryHeld.statInfo.st_ino,
                          curRacingFDStat.st_dev == boundaryHeld.statInfo.st_dev,
                          curRacingFDStat.st_ino == boundaryHeld.statInfo.st_ino,
                          curRacingFDStat.st_mode == boundaryHeld.statInfo.st_mode,
                          curRacingFDStat.st_nlink == boundaryHeld.statInfo.st_nlink,
                          curRacingFDStat.st_size == boundaryHeld.statInfo.st_size,
                          Self.sameTimespec(curRacingFDStat.st_mtimespec, boundaryHeld.statInfo.st_mtimespec),
                          Self.sameTimespec(curRacingFDStat.st_ctimespec, boundaryHeld.statInfo.st_ctimespec) else {
                        return false
                    }
                    return true
                }()

                if canReverseSwap {
                    let injectedReverseFail = consumeReverseRollbackSwapFailureHook()
                    let reverseRes: Int32 = injectedReverseFail
                        ? -1
                        : renameatx_np(dirFD, tempName, dirFD, fileName, UInt32(RENAME_SWAP))
                    if reverseRes == 0 {
                        sealFailure = preserveRollbackConflict()
                        if let sealFailure {
                            let err = Self.enrichConflictSealError(
                                .unreadableFile(
                                    file: label,
                                    reason: "reversed rollback swap for racing canonical replacement; displaced file could not be sealed"
                                ),
                                sealFailure: sealFailure, label: label
                            )
                            cleanupError = err
                            protectedFiles[url] = err
                        }
                    } else {
                        let reverseErr: Int32 = injectedReverseFail ? EIO : errno
                        sealFailure = preserveRollbackConflict()
                        let err = Self.enrichConflictSealError(
                            .unreadableFile(
                                file: label,
                                reason: "failed to reverse rollback swap for racing canonical replacement (\(String(cString: strerror(reverseErr)))); displaced file was preserved"
                            ),
                            sealFailure: sealFailure, label: label
                        )
                        cleanupError = err
                        protectedFiles[url] = err
                    }
                } else {
                    // Either canonical or racing temp identity changed before reverse swap: preserve canonical
                    // as-is and seal uncertain residue at `tempName` without running a second swap (A-S3-73).
                    if dirValid && fstatat(dirFD, tempName, &curTempStat, AT_SYMLINK_NOFOLLOW) == 0 {
                        if (curTempStat.st_mode & S_IFMT) == S_IFREG && curTempStat.st_uid == geteuid() {
                            sealFailure = sealStagingEntryToConflict(
                                dirFD: dirFD, name: tempName, expectedObservedStat: curTempStat,
                                fileName: fileName, txID: txID, dirValidationURL: url,
                                revalidateDir: revalidateDir, label: label
                            )
                        } else {
                            sealFailure = preserveRollbackConflict()
                        }
                    }
                    let err = Self.enrichConflictSealError(
                        .unreadableFile(
                            file: label,
                            reason: "identities changed before reversing racing rollback swap; canonical file and staged residue were preserved"
                        ),
                        sealFailure: sealFailure, label: label
                    )
                    cleanupError = err
                    protectedFiles[url] = err
                }
            }
        case .success(nil), .failure:
            // Swap-boundary read failed or vanished: ownership is uncertain; never swap again or unlink `tempName`.
            // Mark `restored = false` and protect `url` so retryable callers fail closed (N-S3-R14-03, A-S3-73).
            restored = false
            sealFailure = preserveRollbackConflict()
            let baseReason: String
            if case .failure(let readErr) = swapBoundaryRead {
                baseReason = "post-rollback staging verification failed (\(readErr.localizedDescription)); staged object was preserved"
            } else {
                baseReason = "post-rollback staging file disappeared before verification; existing state was preserved"
            }
            let err = Self.enrichConflictSealError(.unreadableFile(file: label, reason: baseReason), sealFailure: sealFailure, label: label)
            cleanupError = err
            protectedFiles[url] = err
        }
        _ = fsync(dirFD)
        return RollbackOutcome(restored: restored, sealFailure: sealFailure, cleanupError: cleanupError, cleanupWarning: cleanupWarning)
    }

    /// Atomic TOCTOU-free private write protocol (A-S3-02, A-S3-18, A-S3-19, A-S3-20, A-S3-21, A-S3-22, A-S3-24, A-S3-27, A-S3-30):
    /// - Incomplete pre-fsync writes live under `.stage.tmp` (never auto-deleted without durable digest evidence).
    /// - Fsynced pre-commit files rename to `.<fileName>.<UUID>.<newDigestHex>.write.tmp` (cryptographically verifiable).
    /// - Active swaps use `.<fileName>.<UUID>.<expectedDigestHex>.<newDigestHex>.swap.tmp`, preserving durable
    ///   ownership evidence while resolving prior verified swaps before advancing through subsequent legitimate writes
    ///   and immediately sealing failed live-verification swaps as `.conflict.stage.tmp`.
    /// - Error-path cleanup verifies open-fd identity or full SHA-256 content before any unlink.
    /// - Once canonical commit is durably verified (or survives an unsuccessful rollback with `newDigest`),
    ///   conflict protection is preserved while wrapping committed status for index receipts.
    private func atomicPrivateWrite(_ data: Data, dirFD: Int32, fileName: String, url: URL, label: String) throws -> String? {
        if let injected = consumeWriteErrorHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: injected)
        }
        let expectedTarget = try validateDestinationForCommit(dirFD: dirFD, fileName: fileName, url: url, label: label)
        let expectedDigest = expectedTarget?.digest
        let replacementRequiredCanonical: RequiredCanonicalSpec? = expectedTarget.map {
            RequiredCanonicalSpec(
                fileName: fileName,
                expectedHex: Self.digestHex($0.digest),
                requireValid: false,
                requirePrivateMode: false,
                requireSingleLink: true,
                expectedIno: $0.ino
            )
        }
        if let expectedDigest {
            // Resolve any verified leftover `.swap.tmp` from a prior failed cleanup BEFORE advancing
            // `fileName` to a newer version so recovery can always require exact `newHex` matching (A-S3-20).
            let swapOutcome = try resolveOwnedSwapsForLiveCanonical(
                in: dirFD,
                forFileName: fileName,
                dirValidationURL: url,
                protectionURL: url,
                label: label,
                liveCanonicalHex: Self.digestHex(expectedDigest),
                unlinkPromoted: true
            )
            if let swapConflict = swapOutcome.primaryError {
                throw swapConflict
            }
        } else {
            // Resolve any verified leftover `.remove.tmp` from a prior committed automatic removal while
            // canonical `fileName` is still absent, before creating a new canonical file (A-S3-45, N-S3-R13-01).
            if let removeConflict = try resolveOwnedRemovalsForAbsentCanonical(
                in: dirFD,
                forFileName: fileName,
                dirValidationURL: url,
                protectionURL: url,
                label: label
            ) {
                throw removeConflict
            }
        }
        let newDigest = SHA256.hash(data: data)
        let newDigestHex = Self.digestHex(newDigest)
        let interrupt = interruptAtStage

        let txID = UUID().uuidString
        let initialStageName = ".\(fileName).\(txID).stage.tmp"
        let fd = openat(dirFD, initialStageName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(errno)))
        }
        guard let createdStagingIdentity = captureCreatedFileIdentity(fd) else {
            close(fd)
            throw MetricsStoreError.writeFailed(
                file: label,
                reason: "failed to capture created staging file identity; temporary file left intact"
            )
        }
        let newStagingIno = createdStagingIdentity.ino
        do {
            try performFchmod(fd, mode: S_IRUSR | S_IWUSR, label: label)
        } catch let error as MetricsStoreError {
            let cleanupOutcome = safeUnlinkOpenTempFD(
                dirFD: dirFD, name: initialStageName, fd: fd, expectedBytes: Data(),
                expectedIno: newStagingIno,
                fileName: fileName, txID: txID, dirValidationURL: url,
                protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes
            )
            let finalErr = Self.mergeCleanupOutcome(error, outcome: cleanupOutcome, label: label)
            if cleanupOutcome.integrityError != nil { protectedFiles[url] = finalErr }
            throw finalErr
        }
        let (writeError, verifiedWritten) = writeAllAndFsync(data: data, fd: fd, interruptStage: interrupt)
        if let writeError {
            var cleanupOutcome = CleanupOutcome(integrityError: nil, warning: nil)
            if interrupt == .beforeFsync {
                close(fd)
            } else {
                // When complete bytes were written during a replacement (e.g. fsync failure), require exact
                // canonical survival before unlinking so the last good copy is never deleted (A-S3-49).
                let fsyncRequiredCanonical = (verifiedWritten == data) ? replacementRequiredCanonical : nil
                cleanupOutcome = safeUnlinkOpenTempFD(
                    dirFD: dirFD, name: initialStageName, fd: fd, expectedBytes: verifiedWritten,
                    expectedIno: newStagingIno,
                    fileName: fileName, txID: txID, dirValidationURL: url,
                    protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes,
                    requiredCanonical: fsyncRequiredCanonical
                )
            }
            let finalErr = Self.mergeCleanupOutcome(
                .writeFailed(file: label, reason: writeError),
                outcome: cleanupOutcome, label: label
            )
            if cleanupOutcome.integrityError != nil { protectedFiles[url] = finalErr }
            throw finalErr
        }
        close(fd)

        // Complete bytes are now fsync'd on disk; bind exact UUID + replacement canonical digest + original
        // inode (or explicit creation marker) + created staging inode (`s<newStagingIno>`) + new SHA-256
        // digest BEFORE `.beforeCommit` so interrupted replacement and failed-seal recovery reject any
        // substituted inode (A-S3-19, A-S3-20, A-S3-55, A-S3-65, A-S3-71).
        let writeName: String
        if let expectedTarget {
            let expectedDigestHex = Self.digestHex(expectedTarget.digest)
            writeName = ".\(fileName).\(txID).\(expectedDigestHex).\(newDigestHex).i\(expectedTarget.ino).s\(newStagingIno).write.tmp"
        } else {
            writeName = ".\(fileName).\(txID).\(newDigestHex).s\(newStagingIno).create.write.tmp"
        }
        let injectedInitialRenameFail = consumeInitialStageRenameFailureHook()
        let initialRenameRes: Int32 = injectedInitialRenameFail
            ? -1
            : renameatx_np(dirFD, initialStageName, dirFD, writeName, UInt32(RENAME_EXCL))
        guard initialRenameRes == 0 else {
            let err: Int32 = injectedInitialRenameFail ? EIO : errno
            let cleanupOutcome = safeUnlinkVerifiedTemp(
                dirFD: dirFD, name: initialStageName, expectedDigestHex: newDigestHex,
                expectedIno: newStagingIno,
                fileName: fileName, txID: txID, dirValidationURL: url,
                protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes,
                requiredCanonical: replacementRequiredCanonical
            )
            let finalErr = Self.mergeCleanupOutcome(
                .writeFailed(file: label, reason: String(cString: strerror(err))),
                outcome: cleanupOutcome, label: label
            )
            if cleanupOutcome.integrityError != nil { protectedFiles[url] = finalErr }
            throw finalErr
        }

        if interrupt == .beforeCommit {
            _ = fsync(dirFD)
            throw MetricsStoreError.writeFailed(file: label, reason: "simulated interruption before commit")
        }

        func canonicalSurvivesWithNewDigest() -> Bool {
            verifyCanonicalHeld(
                dirFD: dirFD,
                fileName: fileName,
                expectedHex: newDigestHex,
                requireValid: false,
                requirePrivateMode: true,
                requireSingleLink: true,
                expectedIno: newStagingIno,
                disallowedIno: expectedTarget?.ino,
                dirValidationURL: url,
                label: label,
                maxBytes: Self.maxJSONFileBytes
            ).isValid
        }

        if let expectedTarget {
            let expectedDigest = expectedTarget.digest
            beforeCommitHook?(.replace(url))
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
            } catch let error as MetricsStoreError {
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: dirFD, name: writeName, expectedDigestHex: newDigestHex,
                    expectedIno: newStagingIno,
                    fileName: fileName, txID: txID, dirValidationURL: url,
                    protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes,
                    requiredCanonical: replacementRequiredCanonical
                )
                let finalErr = Self.mergeCleanupOutcome(error, outcome: cleanupOutcome, label: label)
                recordIfIntegrity(finalErr, url: url)
                throw finalErr
            }
            // Enforce private 0600 mode, single-link ownership, and exact created inode on prepared staging before publishing (A-S3-48, A-S3-67, A-S3-71).
            try verifyPreparedStagingBeforePublish(
                dirFD: dirFD, name: writeName, expectedDigest: newDigest,
                expectedIno: newStagingIno,
                fileName: fileName, txID: txID, dirValidationURL: url,
                protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes
            )
            // Content-addressed swap name binds `expectedDigest`, `newDigest`, original canonical inode
            // (`i<origIno>`), AND created staging inode (`s<newStagingIno>`) so pre-swap vs post-swap state
            // and rejected inode substitutions stay unambiguous across failed seals and sweeps (A-S3-20, A-S3-58, A-S3-71).
            let expectedDigestHex = Self.digestHex(expectedDigest)
            let swapName = ".\(fileName).\(txID).\(expectedDigestHex).\(newDigestHex).i\(expectedTarget.ino).s\(newStagingIno).swap.tmp"
            guard renameatx_np(dirFD, writeName, dirFD, swapName, UInt32(RENAME_EXCL)) == 0 else {
                let err = errno
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: dirFD, name: writeName, expectedDigestHex: newDigestHex,
                    expectedIno: newStagingIno,
                    fileName: fileName, txID: txID, dirValidationURL: url,
                    protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes,
                    requiredCanonical: replacementRequiredCanonical
                )
                let finalErr = Self.mergeCleanupOutcome(
                    .writeFailed(file: label, reason: String(cString: strerror(err))),
                    outcome: cleanupOutcome, label: label
                )
                if cleanupOutcome.integrityError != nil { protectedFiles[url] = finalErr }
                throw finalErr
            }
            if interrupt == .beforeSwap {
                _ = fsync(dirFD)
                throw MetricsStoreError.writeFailed(file: label, reason: "simulated interruption before swap")
            }
            let injectedSwapFail = consumeCommitSwapFailureHook()
            let swapRes: Int32 = injectedSwapFail ? -1 : renameatx_np(dirFD, swapName, dirFD, fileName, UInt32(RENAME_SWAP))
            if swapRes != 0 {
                let err: Int32 = injectedSwapFail ? EIO : errno
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: dirFD, name: swapName, expectedDigestHex: newDigestHex,
                    expectedIno: newStagingIno,
                    fileName: fileName, txID: txID, dirValidationURL: url,
                    protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes,
                    requiredCanonical: replacementRequiredCanonical
                )
                if err == ENOENT {
                    let baseErr = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                    let finalErr = Self.mergeCleanupOutcome(baseErr, outcome: cleanupOutcome, label: label)
                    protectedFiles[url] = finalErr
                    throw finalErr
                }
                if let integrityErr = cleanupOutcome.integrityError {
                    let finalErr = Self.appendWarning(integrityErr, prefix: "staging cleanup warning", warning: cleanupOutcome.warning, label: label)
                    protectedFiles[url] = finalErr
                    throw finalErr
                }
                throw Self.mergeCleanupOutcome(
                    .writeFailed(file: label, reason: String(cString: strerror(err))),
                    outcome: cleanupOutcome, label: label
                )
            }

            // Verify the exact displaced inode that was swapped into `swapName` matches `expectedDigest`.
            let displacedResult: Result<Data?, MetricsStoreError>
            do {
                displacedResult = .success(try readRegularFile(dirFD: dirFD, name: swapName, label: label, maxBytes: Self.maxJSONFileBytes))
            } catch let error as MetricsStoreError {
                displacedResult = .failure(error)
            }

            switch displacedResult {
            case .success(let displacedData?) where SHA256.hash(data: displacedData) == expectedDigest:
                beforeTrustAdvanceHook?(.replace(url))
                do {
                    try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                } catch let error as MetricsStoreError {
                    let rb = rollbackDisplacedFileLocked(
                        dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                        newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                        restoredCanonicalHex: expectedDigestHex, revalidateDir: false, label: label, url: url
                    )
                    let finalErr = Self.mergeRollbackError(error, rollback: rb, label: label)
                    recordIfIntegrity(finalErr, url: url)
                    throw finalErr
                }
                // Check live `fileName` FIRST, then open and HOLD `displacedFD` through final cleanup verification (A-S3-19).
                let finalLive: Result<Data?, MetricsStoreError>
                do {
                    finalLive = .success(try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes))
                } catch let error as MetricsStoreError {
                    finalLive = .failure(error)
                }
                guard case .success(let finalLiveData?) = finalLive, SHA256.hash(data: finalLiveData) == newDigest else {
                    // Canonical destination disappeared, became unreadable, or was replaced after swap:
                    // immediately seal the original copy at `swapName` as `.conflict.stage.tmp` so recovery
                    // can NEVER unlink the last surviving original copy (A-S3-20)!
                    let conflictName = ".\(fileName).\(txID).conflict.stage.tmp"
                    let sealFailure = performConflictRename(dirFD: dirFD, from: swapName, to: conflictName)
                    _ = fsync(dirFD)
                    let baseErr: MetricsStoreError
                    switch finalLive {
                    case .success(let changed?): baseErr = classifyExternalReplacement(changed, label: label)
                    case .success(nil): baseErr = .unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                    case .failure(let readErr): baseErr = readErr
                    }
                    let finalErr = Self.enrichConflictSealError(baseErr, sealFailure: sealFailure, label: label)
                    protectedFiles[url] = finalErr
                    throw finalErr
                }

                let finalDisplaced: Result<(fd: Int32, data: Data, statInfo: stat)?, MetricsStoreError>
                do {
                    finalDisplaced = .success(try openRegularFileHeldFD(dirFD: dirFD, name: swapName, label: label, maxBytes: Self.maxJSONFileBytes))
                } catch let error as MetricsStoreError {
                    finalDisplaced = .failure(error)
                }
                guard case .success(let held?) = finalDisplaced else {
                    let rb = rollbackDisplacedFileLocked(
                        dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                        newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                        restoredCanonicalHex: nil, label: label, url: url
                    )
                    let baseErr: MetricsStoreError
                    switch finalDisplaced {
                    case .success(nil): baseErr = .unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                    case .failure(let readErr): baseErr = readErr
                    default: baseErr = .unreadableFile(file: label, reason: "unexpected state")
                    }
                    let err = Self.mergeRollbackError(baseErr, rollback: rb, label: label)
                    protectedFiles[url] = err
                    if canonicalSurvivesWithNewDigest() {
                        throw CommittedWithStagingConflict(underlying: err)
                    }
                    throw err
                }
                defer { close(held.fd) }
                guard held.statInfo.st_ino == expectedTarget.ino,
                      SHA256.hash(data: held.data) == expectedDigest else {
                    let rb = rollbackDisplacedFileLocked(
                        dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                        newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                        restoredCanonicalHex: Self.digestHex(SHA256.hash(data: held.data)),
                        label: label, url: url
                    )
                    let baseErr: MetricsStoreError = SHA256.hash(data: held.data) == expectedDigest
                        ? .unreadableFile(
                            file: label,
                            reason: "displaced staging file was replaced by a different inode; existing file and permissions were preserved"
                        )
                        : classifyExternalReplacement(held.data, label: label)
                    let err = Self.mergeRollbackError(baseErr, rollback: rb, label: label)
                    protectedFiles[url] = err
                    if canonicalSurvivesWithNewDigest() {
                        throw CommittedWithStagingConflict(underlying: err)
                    }
                    throw err
                }

                func handleDisplacedIdentityOrMetadataChanged() throws -> Never {
                    let rb = rollbackDisplacedFileLocked(
                        dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                        newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                        restoredCanonicalHex: expectedDigestHex, label: label, url: url
                    )
                    let err = Self.mergeRollbackError(
                        .unreadableFile(
                            file: label,
                            reason: "staging file moved, replaced, modified, has multiple hard links, or changed ownership; existing file and permissions were preserved"
                        ),
                        rollback: rb,
                        label: label
                    )
                    protectedFiles[url] = err
                    if canonicalSurvivesWithNewDigest() {
                        throw CommittedWithStagingConflict(underlying: err)
                    }
                    throw err
                }

                func verifyDisplacedStillIntact(baselineStat: stat) throws -> stat {
                    switch verifyHeldDisplacedForCommit(
                        dirFD: dirFD,
                        name: swapName,
                        fd: held.fd,
                        expectedIno: expectedTarget.ino,
                        expectedDigest: expectedDigest,
                        initialStat: baselineStat,
                        maxBytes: Self.maxJSONFileBytes
                    ) {
                    case .intact(let st):
                        return st
                    case .modifiedContent(let changedData):
                        let rb = rollbackDisplacedFileLocked(
                            dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                            newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                            restoredCanonicalHex: Self.digestHex(SHA256.hash(data: changedData)),
                            restoredCanonicalIno: expectedTarget.ino, label: label, url: url
                        )
                        let err = Self.mergeRollbackError(classifyExternalReplacement(changedData, label: label), rollback: rb, label: label)
                        protectedFiles[url] = err
                        if canonicalSurvivesWithNewDigest() {
                            throw CommittedWithStagingConflict(underlying: err)
                        }
                        throw err
                    case .identityOrMetadataChanged:
                        try handleDisplacedIdentityOrMetadataChanged()
                    }
                }

                func handleCanonicalMissingOrChanged() throws -> Never {
                    let conflictName = ".\(fileName).\(txID).conflict.stage.tmp"
                    let sealFailure = performConflictRename(dirFD: dirFD, from: swapName, to: conflictName)
                    _ = fsync(dirFD)
                    let baseErr: MetricsStoreError
                    do {
                        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                        if let changed = try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) {
                            if SHA256.hash(data: changed) == newDigest {
                                baseErr = .unreadableFile(
                                    file: label,
                                    reason: "published file permissions, link count, identity, or directory changed externally; existing state was preserved"
                                )
                            } else {
                                baseErr = classifyExternalReplacement(changed, label: label)
                            }
                        } else {
                            baseErr = .unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                        }
                    } catch let readErr as MetricsStoreError {
                        baseErr = readErr
                    }
                    let finalErr = Self.enrichConflictSealError(baseErr, sealFailure: sealFailure, label: label)
                    protectedFiles[url] = finalErr
                    throw finalErr
                }

                // Deterministic test boundary between displaced-file hashing and final canonical revalidation (A-S3-38).
                afterFinalDisplacedReadHook?(url)

                var verifiedDisplacedStat = try verifyDisplacedStillIntact(baselineStat: held.statInfo)

                // Revalidate canonical B via held descriptor AFTER displaced verification and IMMEDIATELY before
                // permission tightening and trust advancement, requiring private mode + single-link ownership +
                // exact created inode on newly published JSON and distinguishing canonical loss from transient
                // decoder failure (A-S3-38, A-S3-44, A-S3-48, A-S3-67, A-S3-74).
                func verifyPublishedCanonicalForCommit() throws -> stat {
                    switch verifyCanonicalHeld(
                        dirFD: dirFD,
                        fileName: fileName,
                        expectedHex: newDigestHex,
                        requireValid: true,
                        requirePrivateMode: true,
                        requireSingleLink: true,
                        expectedIno: newStagingIno,
                        disallowedIno: expectedTarget.ino,
                        dirValidationURL: url,
                        label: label,
                        maxBytes: Self.maxJSONFileBytes
                    ) {
                    case .valid(let canonStat):
                        return canonStat
                    case .decoderFailed(let decodeErr):
                        let rb = rollbackDisplacedFileLocked(
                            dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                            newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                            restoredCanonicalHex: expectedDigestHex,
                            restoredCanonicalIno: expectedTarget.ino, label: label, url: url
                        )
                        if rb.restored && rb.cleanupError == nil && rb.sealFailure == nil && protectedFiles[url] == nil && verifyCanonicalHeld(
                            dirFD: dirFD,
                            fileName: fileName,
                            expectedHex: expectedDigestHex,
                            requireValid: false,
                            requirePrivateMode: false,
                            requireSingleLink: true,
                            expectedIno: expectedTarget.ino,
                            dirValidationURL: url,
                            label: label,
                            maxBytes: Self.maxJSONFileBytes
                        ).isValid {
                            throw Self.appendWarning(
                                .writeFailed(
                                    file: label,
                                    reason: "canonical decoder check failed; prior file restored (\(decodeErr.localizedDescription))"
                                ),
                                prefix: "rollback cleanup warning",
                                warning: rb.cleanupWarning,
                                label: label
                            )
                        }
                        if canonicalSurvivesWithNewDigest() {
                            let conflictErr = Self.mergeRollbackError(
                                .unreadableFile(
                                    file: label,
                                    reason: "canonical decoder check failed and rollback could not restore prior file; committed file was preserved (\(decodeErr.localizedDescription))"
                                ),
                                rollback: rb,
                                label: label
                            )
                            protectedFiles[url] = conflictErr
                            throw CommittedWithStagingConflict(underlying: conflictErr)
                        }
                        let integrityErr = Self.mergeRollbackError(
                            .unreadableFile(
                                file: label,
                                reason: "file changed during failed decoder verification rollback; existing state was preserved"
                            ),
                            rollback: rb,
                            label: label
                        )
                        protectedFiles[url] = integrityErr
                        throw integrityErr
                    case .missingOrChanged:
                        try handleCanonicalMissingOrChanged()
                    }
                }

                // Cheap zero-hash joint bracket run AFTER expensive hashing right before `fchmod` and
                // before advancing `trustedState` so canonical verification cannot go stale across
                // displaced hashing (A-S3-74).
                func verifyJointCommitBracket(canonicalStat: stat, displacedStat: stat, requirePrivateDisplaced: Bool) throws {
                    guard verifyCanonicalStatUnchangedFast(
                        dirFD: dirFD,
                        fileName: fileName,
                        expectedStat: canonicalStat,
                        requirePrivateMode: true,
                        requireSingleLink: true,
                        dirValidationURL: url,
                        label: label
                    ) else {
                        try handleCanonicalMissingOrChanged()
                    }
                    guard verifyHeldDisplacedStatUnchangedFast(
                        dirFD: dirFD,
                        name: swapName,
                        fd: held.fd,
                        expectedIno: expectedTarget.ino,
                        expectedStat: displacedStat,
                        requirePrivateMode: requirePrivateDisplaced
                    ) else {
                        try handleDisplacedIdentityOrMetadataChanged()
                    }
                }

                var verifiedCanonicalStat = try verifyPublishedCanonicalForCommit()
                // Recheck held displaced descriptor IMMEDIATELY after canonical verification and right before
                // permission tightening / trust advancement, then run the cheap zero-hash canonical + displaced
                // bracket so canonical cannot go stale during displaced hashing (A-S3-74, A-S3-78).
                afterPreChmodCanonicalVerifyHook?(url)
                verifiedDisplacedStat = try verifyDisplacedStillIntact(baselineStat: verifiedDisplacedStat)
                try verifyJointCommitBracket(
                    canonicalStat: verifiedCanonicalStat,
                    displacedStat: verifiedDisplacedStat,
                    requirePrivateDisplaced: false
                )
                if (verifiedDisplacedStat.st_mode & 0o077) != 0 {
                    do {
                        try performDisplacedFchmod(held.fd, mode: S_IRUSR | S_IWUSR, label: label)
                    } catch let chmodErr as MetricsStoreError {
                        let rb = rollbackDisplacedFileLocked(
                            dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                            newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                            restoredCanonicalHex: expectedDigestHex,
                            restoredCanonicalIno: expectedTarget.ino, label: label, url: url
                        )
                        // Check `rb.restored` and zero rollback cleanup/protection errors BEFORE
                        // `canonicalSurvivesWithNewDigest()` so clean identical-bytes rollback returns retryable
                        // `chmodErr`, while uncertain/failed rollback fails closed with protection (N-S3-R13-03, A-S3-47, N-S3-R14-03, A-S3-62, A-S3-66).
                        if rb.restored && rb.cleanupError == nil && rb.sealFailure == nil && protectedFiles[url] == nil && verifyCanonicalHeld(
                            dirFD: dirFD,
                            fileName: fileName,
                            expectedHex: expectedDigestHex,
                            requireValid: false,
                            requirePrivateMode: false,
                            requireSingleLink: true,
                            expectedIno: expectedTarget.ino,
                            dirValidationURL: url,
                            label: label,
                            maxBytes: Self.maxJSONFileBytes
                        ).isValid {
                            throw Self.appendWarning(
                                chmodErr,
                                prefix: "rollback cleanup warning",
                                warning: rb.cleanupWarning,
                                label: label
                            )
                        }
                        if canonicalSurvivesWithNewDigest() {
                            let conflictErr = Self.mergeRollbackError(
                                .unreadableFile(
                                    file: label,
                                    reason: "failed to tighten displaced file permissions and rollback could not restore prior file; existing state was preserved"
                                ),
                                rollback: rb,
                                label: label
                            )
                            protectedFiles[url] = conflictErr
                            throw CommittedWithStagingConflict(underlying: conflictErr)
                        }
                        let integrityErr = Self.mergeRollbackError(
                            .unreadableFile(
                                file: label,
                                reason: "file changed during failed permission tightening rollback; existing state was preserved"
                            ),
                            rollback: rb,
                            label: label
                        )
                        protectedFiles[url] = integrityErr
                        throw integrityErr
                    }
                    // Verify tightened private mode, regular ownership, single link, inode, size, and unchanged mtime
                    // on `postChmodStat`, then revalidate both canonical B and the displaced descriptor plus a final
                    // cheap joint bracket right before advancing trust (A-S3-74, A-S3-78, N-S3-R24-02).
                    var postChmodStat = stat()
                    guard fstat(held.fd, &postChmodStat) == 0,
                          postChmodStat.st_dev == verifiedDisplacedStat.st_dev,
                          postChmodStat.st_ino == expectedTarget.ino,
                          (postChmodStat.st_mode & S_IFMT) == S_IFREG,
                          postChmodStat.st_uid == geteuid(),
                          (postChmodStat.st_mode & 0o077) == 0,
                          postChmodStat.st_nlink == 1,
                          postChmodStat.st_size == verifiedDisplacedStat.st_size,
                          Self.sameTimespec(postChmodStat.st_mtimespec, verifiedDisplacedStat.st_mtimespec) else {
                        let rb = rollbackDisplacedFileLocked(
                            dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                            newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                            restoredCanonicalHex: expectedDigestHex,
                            restoredCanonicalIno: expectedTarget.ino, label: label, url: url
                        )
                        let err = Self.mergeRollbackError(
                            .unreadableFile(file: label, reason: "displaced staging descriptor could not be verified after permission tightening"),
                            rollback: rb, label: label
                        )
                        protectedFiles[url] = err
                        if canonicalSurvivesWithNewDigest() { throw CommittedWithStagingConflict(underlying: err) }
                        throw err
                    }
                    verifiedCanonicalStat = try verifyPublishedCanonicalForCommit()
                    verifiedDisplacedStat = try verifyDisplacedStillIntact(baselineStat: postChmodStat)
                    try verifyJointCommitBracket(
                        canonicalStat: verifiedCanonicalStat,
                        displacedStat: verifiedDisplacedStat,
                        requirePrivateDisplaced: true
                    )
                }

                // Canonical commit is durably verified on disk: advance trust FIRST, while retaining
                // replacement-specific `.swap.tmp(A, B)` evidence through final cleanup and recovery instead
                // of promoting to single-digest `.owned.tmp` (A-S3-21, A-S3-22, A-S3-38, A-S3-42).
                trustedState[url] = .digest(newDigest)
                if interrupt == .afterSwapBeforeUnlink {
                    _ = fsync(dirFD)
                    throw MetricsStoreError.writeFailed(file: label, reason: "simulated interruption after commit swap")
                }
                // Re-verify the held descriptor's identity, metadata, full SHA-256, AND live canonical B survival
                // with private single-link ownership directly on `swapName` right at the cleanup boundary before
                // unlink (A-S3-19, A-S3-27, A-S3-38, A-S3-42, A-S3-50).
                do {
                    let cleanupWarning = try verifyAndUnlinkHeldFD(
                        dirFD: dirFD,
                        name: swapName,
                        fd: held.fd,
                        expectedDigestHex: expectedDigestHex,
                        expectedIno: expectedTarget.ino,
                        fileName: fileName,
                        txID: txID,
                        dirValidationURL: url,
                        protectionURL: url,
                        label: label,
                        maxBytes: Self.maxJSONFileBytes,
                        revalidateDir: true,
                        requiredCanonical: RequiredCanonicalSpec(
                            fileName: fileName,
                            expectedHex: newDigestHex,
                            requireValid: true,
                            requirePrivateMode: true,
                            requireSingleLink: true,
                            expectedIno: newStagingIno,
                            disallowedIno: expectedTarget.ino
                        )
                    )
                    _ = fsync(dirFD)
                    return cleanupWarning
                } catch let conflict as MetricsStoreError {
                    _ = fsync(dirFD)
                    // Only report committed success when canonical B STILL survives on disk with private
                    // single-link ownership; otherwise reconcile premature trust advancement and propagate
                    // the integrity error directly (A-S3-38, A-S3-50).
                    switch verifyCanonicalHeld(
                        dirFD: dirFD,
                        fileName: fileName,
                        expectedHex: newDigestHex,
                        requireValid: true,
                        requirePrivateMode: true,
                        requireSingleLink: true,
                        expectedIno: newStagingIno,
                        disallowedIno: expectedTarget.ino,
                        dirValidationURL: url,
                        label: label,
                        maxBytes: Self.maxJSONFileBytes
                    ) {
                    case .valid, .decoderFailed:
                        throw CommittedWithStagingConflict(underlying: conflict)
                    case .missingOrChanged:
                        trustedState[url] = .digest(expectedDigest)
                        protectedFiles[url] = conflict
                        throw conflict
                    }
                }

            case .success(let displacedData?):
                let rb = rollbackDisplacedFileLocked(
                    dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                    newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                    restoredCanonicalHex: Self.digestHex(SHA256.hash(data: displacedData)),
                    label: label, url: url
                )
                let err = Self.mergeRollbackError(classifyExternalReplacement(displacedData, label: label), rollback: rb, label: label)
                protectedFiles[url] = err
                if canonicalSurvivesWithNewDigest() {
                    throw CommittedWithStagingConflict(underlying: err)
                }
                throw err

            case .success(nil):
                _ = fsync(dirFD)
                let err = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                protectedFiles[url] = err
                if canonicalSurvivesWithNewDigest() {
                    throw CommittedWithStagingConflict(underlying: err)
                }
                throw err

            case .failure(let displacedError):
                let rb = rollbackDisplacedFileLocked(
                    dirFD: dirFD, fileName: fileName, tempName: swapName, txID: txID,
                    newDigest: newDigest, expectedUncommittedIno: newStagingIno,
                    restoredCanonicalHex: nil, label: label, url: url
                )
                let err = Self.mergeRollbackError(displacedError, rollback: rb, label: label)
                protectedFiles[url] = err
                if canonicalSurvivesWithNewDigest() {
                    throw CommittedWithStagingConflict(underlying: err)
                }
                throw err
            }
        } else {
            beforeCommitHook?(.create(url))
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
            } catch let error as MetricsStoreError {
                let cleanupOutcome = safeUnlinkVerifiedTemp(
                    dirFD: dirFD, name: writeName, expectedDigestHex: newDigestHex,
                    expectedIno: newStagingIno,
                    fileName: fileName, txID: txID, dirValidationURL: url,
                    protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes
                )
                let finalErr = Self.mergeCleanupOutcome(error, outcome: cleanupOutcome, label: label)
                recordIfIntegrity(finalErr, url: url)
                throw finalErr
            }
            // Enforce private 0600 mode, single-link ownership, and exact created inode on prepared staging before publishing (A-S3-48, A-S3-67, A-S3-71).
            try verifyPreparedStagingBeforePublish(
                dirFD: dirFD, name: writeName, expectedDigest: newDigest,
                expectedIno: newStagingIno,
                fileName: fileName, txID: txID, dirValidationURL: url,
                protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes
            )
            // Exclusive rename (RENAME_EXCL) avoids creating any hard-link pair or leftover .write.tmp (A-S3-24).
            let renameRes = renameatx_np(dirFD, writeName, dirFD, fileName, UInt32(RENAME_EXCL))
            let renameErr = errno
            if renameRes == 0 {
                beforeTrustAdvanceHook?(.create(url))
                // Verify newly published canonical file holds exact digest, private 0600 mode, single-link
                // ownership, exact created inode, directory chain, and stable metadata before advancing trust (A-S3-18, A-S3-48, A-S3-67).
                guard verifyCanonicalHeld(
                    dirFD: dirFD,
                    fileName: fileName,
                    expectedHex: newDigestHex,
                    requireValid: false,
                    requirePrivateMode: true,
                    requireSingleLink: true,
                    expectedIno: newStagingIno,
                    dirValidationURL: url,
                    label: label,
                    maxBytes: Self.maxJSONFileBytes
                ).isValid else {
                    _ = fsync(dirFD)
                    let err: MetricsStoreError
                    do {
                        try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                        if let finalLiveData = try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) {
                            if SHA256.hash(data: finalLiveData) == newDigest {
                                err = .unreadableFile(
                                    file: label,
                                    reason: "published file permissions or link count changed externally; existing state was preserved"
                                )
                            } else {
                                err = classifyExternalReplacement(finalLiveData, label: label)
                            }
                        } else {
                            err = .unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                        }
                    } catch let dirOrReadErr as MetricsStoreError {
                        err = dirOrReadErr
                    }
                    protectedFiles[url] = err
                    throw err
                }
                trustedState[url] = .digest(newDigest)
                _ = fsync(dirFD)
                return nil
            }
            let cleanupOutcome = safeUnlinkVerifiedTemp(
                dirFD: dirFD, name: writeName, expectedDigestHex: newDigestHex,
                expectedIno: newStagingIno,
                fileName: fileName, txID: txID, dirValidationURL: url,
                protectionURL: url, label: label, maxBytes: Self.maxJSONFileBytes
            )
            if renameErr == EEXIST {
                let baseErr: MetricsStoreError
                do {
                    if let existing = try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) {
                        baseErr = classifyExternalReplacement(existing, label: label)
                    } else {
                        baseErr = .unreadableFile(file: label, reason: "file was created externally; existing data was preserved")
                    }
                } catch let readErr as MetricsStoreError {
                    baseErr = readErr
                }
                let err = Self.mergeCleanupOutcome(baseErr, outcome: cleanupOutcome, label: label)
                protectedFiles[url] = err
                throw err
            }
            let finalErr = Self.mergeCleanupOutcome(
                .writeFailed(file: label, reason: String(cString: strerror(renameErr))),
                outcome: cleanupOutcome, label: label
            )
            if cleanupOutcome.integrityError != nil { protectedFiles[url] = finalErr }
            throw finalErr
        }
    }

    /// Atomic TOCTOU-free automatic removal for `removeIfEmpty` (A-S3-02, A-S3-18, A-S3-19, A-S3-20, A-S3-21):
    /// Moves `fileName` exclusively to a content-addressed `.remove.tmp` name binding `expectedDigest`,
    /// checks destination absence and holds the staged descriptor through final identity + SHA-256 verification
    /// and unlinkat, advances trust independently of staging cleanup, and keeps failed finalization recoverable.
    private func atomicPrivateRemove(dirFD: Int32, fileName: String, url: URL, label: String) throws -> String? {
        if let injected = consumeWriteErrorHook() {
            throw MetricsStoreError.writeFailed(file: label, reason: injected)
        }
        guard let expectedTarget = try validateDestinationForCommit(dirFD: dirFD, fileName: fileName, url: url, label: label) else {
            if trustedState[url] == nil { trustedState[url] = .absent }
            return nil
        }
        let expectedDigest = expectedTarget.digest
        let swapOutcome = try resolveOwnedSwapsForLiveCanonical(
            in: dirFD,
            forFileName: fileName,
            dirValidationURL: url,
            protectionURL: url,
            label: label,
            liveCanonicalHex: Self.digestHex(expectedDigest),
            unlinkPromoted: true
        )
        if let swapConflict = swapOutcome.primaryError {
            throw swapConflict
        }
        beforeCommitHook?(.remove(url))
        do {
            try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
        } catch let error as MetricsStoreError {
            recordIfIntegrity(error, url: url)
            throw error
        }

        let txID = UUID().uuidString
        let expectedDigestHex = Self.digestHex(expectedDigest)
        let stagedName = ".\(fileName).\(txID).\(expectedDigestHex).i\(expectedTarget.ino).remove.tmp"
        if renameatx_np(dirFD, fileName, dirFD, stagedName, UInt32(RENAME_EXCL)) != 0 {
            let err = errno
            if err == ENOENT {
                let removed = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                protectedFiles[url] = removed
                throw removed
            }
            throw MetricsStoreError.writeFailed(file: label, reason: String(cString: strerror(err)))
        }

        let stagedResult: Result<Data?, MetricsStoreError>
        do {
            stagedResult = .success(try readRegularFile(dirFD: dirFD, name: stagedName, label: label, maxBytes: Self.maxJSONFileBytes))
        } catch let error as MetricsStoreError {
            stagedResult = .failure(error)
        }

        @discardableResult
        func restoreOrMarkConflict() -> (restored: Bool, sealFailure: String?) {
            let restored = renameatx_np(dirFD, stagedName, dirFD, fileName, UInt32(RENAME_EXCL)) == 0
            var sealFailure: String? = nil
            if !restored {
                let conflictName = ".\(fileName).\(txID).conflict.stage.tmp"
                sealFailure = performConflictRename(dirFD: dirFD, from: stagedName, to: conflictName)
            }
            _ = fsync(dirFD)
            return (restored, sealFailure)
        }

        switch stagedResult {
        case .success(let stagedData?) where SHA256.hash(data: stagedData) == expectedDigest:
            beforeTrustAdvanceHook?(.remove(url))
            do {
                try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
            } catch let error as MetricsStoreError {
                let res = restoreOrMarkConflict()
                let finalErr = Self.enrichConflictSealError(error, sealFailure: res.sealFailure, label: label)
                recordIfIntegrity(finalErr, url: url)
                throw finalErr
            }
            // Check destination absence FIRST, then open and HOLD `stagedFD` through final cleanup verification (A-S3-19).
            let finalLive: Result<Data?, MetricsStoreError>
            do {
                finalLive = .success(try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes))
            } catch let error as MetricsStoreError {
                finalLive = .failure(error)
            }
            guard case .success(nil) = finalLive else {
                let res = restoreOrMarkConflict()
                let baseErr: MetricsStoreError
                switch finalLive {
                case .success(let created?): baseErr = classifyExternalReplacement(created, label: label)
                case .success(nil): baseErr = .unreadableFile(file: label, reason: "unexpected state")
                case .failure(let readErr): baseErr = readErr
                }
                let err = Self.enrichConflictSealError(baseErr, sealFailure: res.sealFailure, label: label)
                protectedFiles[url] = err
                throw err
            }

            let finalStaged: Result<(fd: Int32, data: Data, statInfo: stat)?, MetricsStoreError>
            do {
                finalStaged = .success(try openRegularFileHeldFD(dirFD: dirFD, name: stagedName, label: label, maxBytes: Self.maxJSONFileBytes))
            } catch let error as MetricsStoreError {
                finalStaged = .failure(error)
            }
            guard case .success(let held?) = finalStaged else {
                let res = restoreOrMarkConflict()
                let baseErr: MetricsStoreError
                switch finalStaged {
                case .success(nil): baseErr = .unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
                case .failure(let readErr): baseErr = readErr
                default: baseErr = .unreadableFile(file: label, reason: "unexpected state")
                }
                let err = Self.enrichConflictSealError(baseErr, sealFailure: res.sealFailure, label: label)
                protectedFiles[url] = err
                throw err
            }
            defer { close(held.fd) }
            guard held.statInfo.st_ino == expectedTarget.ino,
                  SHA256.hash(data: held.data) == expectedDigest else {
                let res = restoreOrMarkConflict()
                let baseErr: MetricsStoreError = SHA256.hash(data: held.data) == expectedDigest
                    ? .unreadableFile(
                        file: label,
                        reason: "staged removal file was replaced by a different inode; existing file and permissions were preserved"
                    )
                    : classifyExternalReplacement(held.data, label: label)
                let err = Self.enrichConflictSealError(baseErr, sealFailure: res.sealFailure, label: label)
                protectedFiles[url] = err
                throw err
            }

            func verifyRemovalDirectoryAndAbsence() throws {
                do {
                    try revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)
                } catch let error as MetricsStoreError {
                    let res = restoreOrMarkConflict()
                    let finalErr = Self.enrichConflictSealError(error, sealFailure: res.sealFailure, label: label)
                    recordIfIntegrity(finalErr, url: url)
                    throw finalErr
                }
                var absentCheckStat = stat()
                guard fstatat(dirFD, fileName, &absentCheckStat, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else {
                    let res = restoreOrMarkConflict()
                    let baseErr: MetricsStoreError
                    do {
                        if let created = try readRegularFile(dirFD: dirFD, name: fileName, label: label, maxBytes: Self.maxJSONFileBytes) {
                            baseErr = classifyExternalReplacement(created, label: label)
                        } else {
                            baseErr = .unreadableFile(file: label, reason: "file appeared externally before removal completed; existing data was preserved")
                        }
                    } catch let readErr as MetricsStoreError {
                        baseErr = readErr
                    }
                    let err = Self.enrichConflictSealError(baseErr, sealFailure: res.sealFailure, label: label)
                    protectedFiles[url] = err
                    throw err
                }
            }

            func handleStagedIdentityOrMetadataChanged() throws -> Never {
                let res = restoreOrMarkConflict()
                let err = Self.enrichConflictSealError(
                    .unreadableFile(
                        file: label,
                        reason: "staging file moved, replaced, modified, has multiple hard links, or changed ownership; existing file and permissions were preserved"
                    ),
                    sealFailure: res.sealFailure,
                    label: label
                )
                protectedFiles[url] = err
                throw err
            }

            func verifyStagedStillIntact(baselineStat: stat) throws -> stat {
                switch verifyHeldDisplacedForCommit(
                    dirFD: dirFD,
                    name: stagedName,
                    fd: held.fd,
                    expectedIno: expectedTarget.ino,
                    expectedDigest: expectedDigest,
                    initialStat: baselineStat,
                    maxBytes: Self.maxJSONFileBytes
                ) {
                case .intact(let st):
                    return st
                case .modifiedContent(let changedData):
                    let res = restoreOrMarkConflict()
                    let err = Self.enrichConflictSealError(classifyExternalReplacement(changedData, label: label), sealFailure: res.sealFailure, label: label)
                    protectedFiles[url] = err
                    throw err
                case .identityOrMetadataChanged:
                    try handleStagedIdentityOrMetadataChanged()
                }
            }

            // Cheap zero-hash joint bracket run AFTER expensive staged hashing right before `fchmod`
            // and before advancing `trustedState` so absence cannot go stale across staged hashing (A-S3-74).
            func verifyRemovalJointBracket(stagedStat: stat, requirePrivateStaged: Bool) throws {
                try verifyRemovalDirectoryAndAbsence()
                guard verifyHeldDisplacedStatUnchangedFast(
                    dirFD: dirFD,
                    name: stagedName,
                    fd: held.fd,
                    expectedIno: expectedTarget.ino,
                    expectedStat: stagedStat,
                    requirePrivateMode: requirePrivateStaged
                ) else {
                    try handleStagedIdentityOrMetadataChanged()
                }
            }

            afterFinalDisplacedReadHook?(url)
            try verifyRemovalDirectoryAndAbsence()

            // Re-verify staged content, metadata stability, exclusive inode ownership (`st_nlink == 1`),
            // original displaced inode (`expectedTarget.ino`), AND current `stagedName` directory-entry binding
            // BEFORE post-verify absence check, permission tightening, and trust advancement (A-S3-40, A-S3-43, N-S3-R12-01, A-S3-67, A-S3-69, A-S3-74, A-S3-78).
            var verifiedStagedStat = try verifyStagedStillIntact(baselineStat: held.statInfo)
            // Revalidate directory identity and canonical absence AFTER displaced verification and BEFORE
            // permission tightening or trust advancement (A-S3-74).
            afterRemovalDisplacedVerifyHook?(url)
            try verifyRemovalDirectoryAndAbsence()
            // Recheck held staged descriptor IMMEDIATELY after absence revalidation and right before
            // permission tightening / trust advancement, then run the cheap zero-hash absence + staged
            // bracket so canonical recreation cannot go stale across staged hashing (A-S3-74, A-S3-78).
            afterPreChmodCanonicalVerifyHook?(url)
            verifiedStagedStat = try verifyStagedStillIntact(baselineStat: verifiedStagedStat)
            try verifyRemovalJointBracket(stagedStat: verifiedStagedStat, requirePrivateStaged: false)

            if (verifiedStagedStat.st_mode & 0o077) != 0 {
                do {
                    try performDisplacedFchmod(held.fd, mode: S_IRUSR | S_IWUSR, label: label)
                } catch let chmodErr as MetricsStoreError {
                    beforeRemoveRollbackHook?(url)
                    let res = restoreOrMarkConflict()
                    if !res.restored || !verifyCanonicalHeld(
                        dirFD: dirFD,
                        fileName: fileName,
                        expectedHex: expectedDigestHex,
                        requireValid: false,
                        requirePrivateMode: false,
                        requireSingleLink: true,
                        expectedIno: expectedTarget.ino,
                        dirValidationURL: url,
                        label: label,
                        maxBytes: Self.maxJSONFileBytes
                    ).isValid {
                        let integrityErr = Self.enrichConflictSealError(
                            .unreadableFile(
                                file: label,
                                reason: "failed to tighten staged file permissions and rollback could not restore original file; existing state was preserved"
                            ),
                            sealFailure: res.sealFailure,
                            label: label
                        )
                        protectedFiles[url] = integrityErr
                        throw integrityErr
                    }
                    throw chmodErr
                }
                // Verify tightened private mode, regular ownership, single link, inode, size, and unchanged mtime
                // on `postChmodStat`, then revalidate directory identity, canonical absence, held staged descriptor,
                // and a final cheap joint bracket right before advancing trust (A-S3-74, A-S3-78, N-S3-R24-02).
                var postChmodStat = stat()
                guard fstat(held.fd, &postChmodStat) == 0,
                      postChmodStat.st_dev == verifiedStagedStat.st_dev,
                      postChmodStat.st_ino == expectedTarget.ino,
                      (postChmodStat.st_mode & S_IFMT) == S_IFREG,
                      postChmodStat.st_uid == geteuid(),
                      (postChmodStat.st_mode & 0o077) == 0,
                      postChmodStat.st_nlink == 1,
                      postChmodStat.st_size == verifiedStagedStat.st_size,
                      Self.sameTimespec(postChmodStat.st_mtimespec, verifiedStagedStat.st_mtimespec) else {
                    let res = restoreOrMarkConflict()
                    let err = Self.enrichConflictSealError(
                        .unreadableFile(file: label, reason: "staged removal descriptor could not be verified after permission tightening"),
                        sealFailure: res.sealFailure, label: label
                    )
                    protectedFiles[url] = err
                    throw err
                }
                try verifyRemovalDirectoryAndAbsence()
                verifiedStagedStat = try verifyStagedStillIntact(baselineStat: postChmodStat)
                try verifyRemovalJointBracket(stagedStat: verifiedStagedStat, requirePrivateStaged: true)
            }

            // Canonical removal is durably verified: advance trust FIRST, decoupled from staging cleanup (A-S3-21),
            // while retaining removal-specific `.remove.owned.tmp` recovery evidence through final unlink so
            // reopened recovery STILL requires canonical absence and exact original inode if conflict sealing fails (A-S3-74, A-S3-77).
            trustedState[url] = .absent
            beforeRemovalOwnedRenameHook?(url)
            let promotedName = ".\(fileName).\(txID).\(expectedDigestHex).i\(expectedTarget.ino).remove.owned.tmp"
            do {
                try performOwnedRename(dirFD: dirFD, from: stagedName, to: promotedName, label: label)
            } catch {
                // Verify staged descriptor integrity/ownership FIRST, then run cheap final directory identity,
                // canonical absence, and staged metadata checks AFTER expensive hashing before accepting a
                // retryable promotion warning (A-S3-74, A-S3-78).
                let stagedCheck = verifyHeldDisplacedForCommit(
                    dirFD: dirFD,
                    name: stagedName,
                    fd: held.fd,
                    expectedIno: expectedTarget.ino,
                    expectedDigest: expectedDigest,
                    initialStat: verifiedStagedStat,
                    maxBytes: Self.maxJSONFileBytes
                )
                afterFailedPromotionStagedVerifyHook?(url)
                let dirStillValid = (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)) != nil
                var postPromStat = stat()
                let stillAbsent = dirStillValid && fstatat(dirFD, fileName, &postPromStat, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
                let finalStagedMetadataOK: Bool
                if case .intact(let checkedStagedStat) = stagedCheck {
                    finalStagedMetadataOK = verifyHeldDisplacedStatUnchangedFast(
                        dirFD: dirFD,
                        name: stagedName,
                        fd: held.fd,
                        expectedIno: expectedTarget.ino,
                        expectedStat: checkedStagedStat,
                        requirePrivateMode: true
                    )
                } else {
                    finalStagedMetadataOK = false
                }
                guard stillAbsent, finalStagedMetadataOK else {
                    trustedState[url] = .digest(expectedDigest)
                    let res = restoreOrMarkConflict()
                    let baseErr: MetricsStoreError
                    if !stillAbsent {
                        baseErr = .unreadableFile(
                            file: label,
                            reason: "canonical file appeared or directory changed during removal staging promotion (\(error.localizedDescription)); existing data was preserved"
                        )
                    } else if case .modifiedContent(let changedData) = stagedCheck {
                        baseErr = classifyExternalReplacement(changedData, label: label)
                    } else {
                        baseErr = .unreadableFile(
                            file: label,
                            reason: "staged removal object changed, was hard-linked, or moved during failed promotion (\(error.localizedDescription)); existing data was preserved"
                        )
                    }
                    let finalErr = Self.enrichConflictSealError(baseErr, sealFailure: res.sealFailure, label: label)
                    protectedFiles[url] = finalErr
                    throw finalErr
                }
                _ = fsync(dirFD)
                return error.localizedDescription
            }
            do {
                let cleanupWarning = try verifyAndUnlinkHeldFD(
                    dirFD: dirFD,
                    name: promotedName,
                    fd: held.fd,
                    expectedDigestHex: expectedDigestHex,
                    expectedIno: expectedTarget.ino,
                    fileName: fileName,
                    txID: txID,
                    dirValidationURL: url,
                    protectionURL: url,
                    label: label,
                    maxBytes: Self.maxJSONFileBytes,
                    revalidateDir: true,
                    requiredCanonicalAbsent: fileName
                )
                _ = fsync(dirFD)
                return cleanupWarning
            } catch let conflict as MetricsStoreError {
                _ = fsync(dirFD)
                let dirStillValid = (try? revalidateDirectoryChain(dirFD: dirFD, forFileURL: url, label: label)) != nil
                var postUnlinkStat = stat()
                let stillAbsent = dirStillValid && fstatat(dirFD, fileName, &postUnlinkStat, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
                if !stillAbsent {
                    trustedState[url] = .digest(expectedDigest)
                }
                protectedFiles[url] = conflict
                throw conflict
            }

        case .success(let stagedData?):
            // External replacement raced in right before removal: restore exclusively via RENAME_EXCL.
            // If a second external writer already recreated `fileName` (EEXIST) or any error occurs,
            // NEVER unlink `stagedName`; preserve as `.conflict.stage.tmp` so BOTH external payloads survive intact (A-S3-02, A-S3-42, N-S3-R3-01).
            beforeRemoveRollbackHook?(url)
            let res = restoreOrMarkConflict()
            let err = Self.enrichConflictSealError(classifyExternalReplacement(stagedData, label: label), sealFailure: res.sealFailure, label: label)
            protectedFiles[url] = err
            throw err

        case .success(nil):
            // Staged file vanished externally: do not unlink blindly; fail closed and protect.
            _ = fsync(dirFD)
            let err = MetricsStoreError.unreadableFile(file: label, reason: "file was removed externally; existing state was preserved")
            protectedFiles[url] = err
            throw err

        case .failure(let stagedError):
            // Unreadable or non-regular staged object: attempt exclusive restore and NEVER unlink on conflict (A-S3-02, A-S3-42, N-S3-R3-01).
            beforeRemoveRollbackHook?(url)
            let res = restoreOrMarkConflict()
            let err = Self.enrichConflictSealError(stagedError, sealFailure: res.sealFailure, label: label)
            protectedFiles[url] = err
            throw err
        }
    }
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

        add(dayOffset: 0, hour: 9, minutes: 30)
        add(dayOffset: 0, hour: 13, minutes: 60)
        add(dayOffset: 0, hour: 17, minutes: 30)

        let priorDailyMinutes: [(Int, [Int])] = [
            (-1, [45, 45]),
            (-2, [60, 60, 60]),
            (-3, [60, 60, 60, 60]),
            (-4, [60, 60, 30]),
            (-5, [60, 60, 60, 30]),
            (-6, [60, 60]),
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

    static func makeBatteryFile(now: Date) -> BatteryStoreFile {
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
