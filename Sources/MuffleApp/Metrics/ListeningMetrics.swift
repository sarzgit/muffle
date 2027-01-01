import AppKit
import CoreAudio
import Foundation
import MuffleWire
import Observation

/// Coordinates local listening history, efficient CoreAudio output tracking, battery discharge learning,
/// privacy controls, and offline per-device management.
@MainActor
@Observable
final class ListeningMetrics {
    // MARK: - Required Public/Internal Contract

    /// Invoked when battery notifications are sparse while opted in, awake, connected, and unpaused.
    /// Parent routes this through MuffleLink's session coordinator so it defers to control operations.
    @ObservationIgnored var onRefreshBattery: (() -> Void)?
    @ObservationIgnored var onCancelBatteryRefresh: (() -> Void)?
    @ObservationIgnored var onInvalidateBatteryReads: (() -> Void)?

    /// Short duration for today (e.g. "2h", "45m"), or empty string when unavailable, opted out, paused, or 0m.
    private(set) var todayLabel: String = ""

    /// Short battery status or calibration-gated forecast (e.g. "Learning", "Low battery", "Charging", "14-17h until 10%").
    private(set) var batteryLabel: String?

    /// Last measured percentage, relative freshness, and specific reason or forecast detail.
    private(set) var batteryDetail: String?

    // MARK: - UI & Offline Management State

    let isSampleMode: Bool
    private(set) var devices: [MetricsDeviceRecord] = []
    private(set) var connectedDeviceID: String?
    var selectedDeviceID: String? {
        didSet {
            guard selectedDeviceID != oldValue else { return }
            loadSelectedDeviceViews()
            recomputePublishedState()
        }
    }
    private(set) var historySupport: HistorySupportStatus = .supported
    private(set) var storageError: String?
    @ObservationIgnored private var storageErrorKind: MetricsDataKind?
    private(set) var isSleeping = false
    private(set) var isAudioOutputActive = false
    private(set) var lastBatteryEvaluation = BatteryForecastEvaluation(
        label: nil,
        detail: nil,
        rangeHours: nil,
        suppressionReason: .optedOut,
        lastPercent: nil,
        isCharging: false,
        isFresh: false
    )

    /// Incremented whenever history buckets or time-dependent readouts change so views refresh.
    private(set) var dataRevision: UInt64 = 0

    // MARK: - Internal Dependencies

    @ObservationIgnored private let store: MetricsStore?
    @ObservationIgnored private let clock: any MetricsClock
    @ObservationIgnored private let audioMonitor: CoreAudioOutputMonitor
    @ObservationIgnored private let checkpointInterval: Duration
    @ObservationIgnored private let saveDebounceDelay: Duration
    @ObservationIgnored private let retentionSweepInterval: Duration
    @ObservationIgnored private var indexFile = MetricsIndexFile()

    /// Raw Bluetooth address of the currently connected headset. Kept ONLY in memory; never persisted.
    @ObservationIgnored private var connectedRawAddress: String?
    @ObservationIgnored private var connectionGeneration: UInt64 = 0

    @ObservationIgnored private var historyTrackers: [String: HistoryTracker] = [:]
    @ObservationIgnored private var batteryLearners: [String: BatteryLearner] = [:]
    @ObservationIgnored private var batteryConfig: BatteryForecastConfig

    @ObservationIgnored private var checkpointTask: Task<Void, Never>?
    @ObservationIgnored private var batteryPollTask: Task<Void, Never>?
    @ObservationIgnored private var batteryFreshnessTask: Task<Void, Never>?
    @ObservationIgnored private var retentionLoopTask: Task<Void, Never>?
    @ObservationIgnored private var activeRetentionSweepTask: Task<Void, Never>?
    @ObservationIgnored private var retentionSweepQueued = false
    @ObservationIgnored private let sleepObserverBag = WorkspaceObserverBag()
    @ObservationIgnored private var stopped = false
    /// Files that failed to decode or used a newer schema; never overwritten automatically.
    @ObservationIgnored private var protectedFromOverwrite: Set<MetricsDataKind> = []
    /// Tracks an index save that failed with a transient retryable error so shutdown retries it (A-S3-05).
    @ObservationIgnored private var dirtyIndex = false

    // MARK: - Initialization

    /// Standard initializer used by MuffleApp and snapshots (`sample: true` uses isolated in-memory fixtures).
    convenience init(sample: Bool = false) {
        if sample {
            self.init(
                sample: true,
                store: nil,
                clock: SystemMetricsClock(),
                audioBackend: SampleNoopAudioBackend(),
                batteryConfig: BatteryForecastConfig(calibration: MetricsSampleFixtures.sampleCalibration),
                subscribeToWorkspaceNotifications: false
            )
        } else {
            self.init(
                sample: false,
                store: MetricsStore(),
                clock: SystemMetricsClock(),
                audioBackend: LiveCoreAudioBackend(),
                batteryConfig: .default,
                subscribeToWorkspaceNotifications: true
            )
        }
    }

    /// Dependency-injection initializer for deterministic unit tests.
    init(
        sample: Bool = false,
        store: MetricsStore?,
        clock: any MetricsClock,
        audioBackend: any CoreAudioSystemBackend,
        batteryConfig: BatteryForecastConfig = .default,
        checkpointInterval: Duration = .seconds(60),
        saveDebounceDelay: Duration = .milliseconds(250),
        subscribeToWorkspaceNotifications: Bool = false,
        retentionSweepInterval: Duration = .seconds(3600)
    ) {
        self.isSampleMode = sample
        self.store = sample ? nil : store
        self.clock = clock
        self.audioMonitor = CoreAudioOutputMonitor(backend: audioBackend)
        self.batteryConfig = batteryConfig
        self.checkpointInterval = checkpointInterval
        self.saveDebounceDelay = saveDebounceDelay
        self.retentionSweepInterval = retentionSweepInterval

        self.historySupport = sample ? .supported : audioMonitor.supportStatus

        self.audioMonitor.onOutputActivityChange = { [weak self] active in
            self?.handleAudioOutputActivityChanged(active)
        }

        if sample {
            loadSampleFixtures()
        } else {
            loadFromDisk()
        }

        if subscribeToWorkspaceNotifications {
            installSleepWakeObservers()
        }

        recomputePublishedState()

        if !sample && self.store != nil {
            startRetentionScheduler()
        }
    }

    // MARK: - Connection & Battery Input API

    /// Connects or disconnects a headset. Pass `nil` to disconnect.
    /// Raw Bluetooth address stays strictly in memory and is never persisted to disk.
    func connect(address: String?) {
        guard !stopped else { return }

        if isSampleMode {
            if address == nil {
                disconnectInternal()
            } else {
                connectedDeviceID = MetricsSampleFixtures.sampleDeviceID
                selectedDeviceID = MetricsSampleFixtures.sampleDeviceID
                recomputePublishedState()
            }
            return
        }

        guard let rawAddress = address?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAddress.isEmpty else {
            disconnectInternal()
            return
        }

        // Ignore redundant reconnect to the exact same connected raw address.
        if let currentRaw = connectedRawAddress, connectedDeviceID != nil {
            let currentCanonical = DeviceIdentity.normalizeBluetoothAddress(currentRaw)
                ?? currentRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let incomingCanonical = DeviceIdentity.normalizeBluetoothAddress(rawAddress)
                ?? rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if currentCanonical == incomingCanonical {
                return
            }
        }

        // Tear down any previous connection cleanly first.
        disconnectInternal()

        connectionGeneration &+= 1
        connectedRawAddress = rawAddress

        let deviceID: String
        do {
            if let store {
                deviceID = try store.deviceID(forRawAddress: rawAddress)
            } else {
                deviceID = DeviceIdentity.deriveDeviceID(rawAddress: rawAddress, salt: Data("ephemeral-metrics-salt-000000000".utf8))
            }
        } catch {
            storageError = store?.lastError ?? error.localizedDescription
            storageErrorKind = nil
            connectedRawAddress = nil
            recomputePublishedState()
            return
        }

        ensureDeviceRegistered(deviceID: deviceID)
        connectedDeviceID = deviceID
        selectedDeviceID = deviceID
        ensureLoaded(deviceID: deviceID)

        // Start a fresh battery freshness boundary for this connection; do not treat old persisted readings as live.
        batteryLearners[deviceID]?.splitRun(clearLiveFreshness: true)

        updateAudioMonitoring()
        updateBatteryTimers()
        recomputePublishedState()
    }

    /// Updates the human-readable alias for the currently connected device (optional helper; never stores raw MAC).
    func updateConnectedDeviceLabel(_ label: String?) {
        guard let deviceID = connectedDeviceID,
              let clean = label?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clean.isEmpty,
              DeviceIdentity.normalizeBluetoothAddress(clean) == nil
        else { return }
        guard let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        // Only upgrade an auto-generated "Headset N" alias to a clean model name if unused.
        if indexFile.devices[idx].alias.hasPrefix("Headset ") {
            let uniqueAlias = makeUniqueAlias(preferred: clean, excluding: deviceID)
            indexFile.devices[idx].alias = uniqueAlias
            devices = indexFile.devices
            persistIndex()
            recomputePublishedState()
        }
    }

    /// Records a battery reply or notification from the currently connected headset.
    func sampleBattery(_ battery: Battery) {
        recordBatteryObservation(BatteryObservation(battery: battery))
    }

    func invalidateBatterySample() {
        guard !stopped, let id = connectedDeviceID else { return }
        batteryLearners[id]?.splitRun(clearLiveFreshness: true)
        recomputePublishedState()
    }

    func recordBatteryObservation(_ observation: BatteryObservation) {
        guard !stopped, !isSleeping, let deviceID = connectedDeviceID else { return }
        guard let device = deviceRecord(for: deviceID), device.batteryEnabled, !device.batteryPaused else {
            return
        }

        let learner = batteryLearner(for: deviceID)
        let changed = learner.record(observation)
        if changed {
            scheduleBatterySave(deviceID: deviceID)
        }
        // Reset coalesced 10-minute poll timer and 15-minute freshness timer on any valid reply.
        if observation.isValid {
            updateBatteryTimers()
        }
        recomputePublishedState()
    }

    /// Stops all tracking, detaches every CoreAudio listener, cancels timers and flushes pending saves,
    /// and ends any active listening interval before shutdown.
    func stop() {
        guard !stopped else { return }
        // Flush any active interval synchronously before halting.
        if let deviceID = connectedDeviceID,
           let tracker = historyTrackers[deviceID],
           tracker.endActiveInterval()
        {
            saveHistoryNow(deviceID: deviceID)
        }
        if let deviceID = connectedDeviceID {
            batteryLearners[deviceID]?.splitRun(clearLiveFreshness: true)
        }

        stopped = true
        connectionGeneration &+= 1
        connectedDeviceID = nil
        connectedRawAddress = nil
        isAudioOutputActive = false

        audioMonitor.stop()
        cancelCheckpointTimer()
        cancelBatteryTimers()
        cancelRetentionTasks()
        if dirtyIndex {
            _ = persistIndex()
        }
        store?.flushPendingSaves()
        store?.drainIO()
        sleepObserverBag.removeAll()
        recomputePublishedState()
    }

    // MARK: - Sleep / Wake Handling

    func handleWillSleep() {
        guard !stopped else { return }
        isSleeping = true
        onInvalidateBatteryReads?()

        if let deviceID = connectedDeviceID {
            if let tracker = historyTrackers[deviceID], tracker.endActiveInterval() {
                saveHistoryNow(deviceID: deviceID)
            }
            store?.flushPendingSaves(forDeviceID: deviceID)
        }
        isAudioOutputActive = false
        audioMonitor.stop()
        cancelCheckpointTimer()

        // Sleep suspends CLOCK_UPTIME_RAW, so pre-sleep live battery freshness must be invalidated immediately.
        for learner in batteryLearners.values {
            learner.splitRun(clearLiveFreshness: true)
        }
        cancelBatteryTimers()
        recomputePublishedState()
    }

    func handleDidWake() {
        guard !stopped else { return }
        isSleeping = false
        onInvalidateBatteryReads?()

        // Keep live battery freshness invalidated at wake until a new valid post-wake reading arrives.
        for learner in batteryLearners.values {
            learner.splitRun(clearLiveFreshness: true)
        }

        updateAudioMonitoring()
        updateBatteryTimers()

        // Request one coalesced battery refresh on wake if opted in, connected, and unpaused.
        if let deviceID = connectedDeviceID,
           let device = deviceRecord(for: deviceID),
           device.batteryEnabled,
           !device.batteryPaused
        {
            onRefreshBattery?()
        }
        triggerRetentionSweep()
        recomputePublishedState()
    }

    // MARK: - Offline & Online Privacy Controls

    var activeDevice: MetricsDeviceRecord? {
        if let id = selectedDeviceID ?? connectedDeviceID {
            return deviceRecord(for: id)
        }
        return devices.first
    }

    var isHistorySupported: Bool {
        historySupport.isSupported
    }

    func isDeviceConnected(_ deviceID: String) -> Bool {
        connectedDeviceID == deviceID
    }

    func setHistoryEnabled(_ enabled: Bool, for deviceID: String) {
        guard let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard indexFile.devices[idx].historyEnabled != enabled else { return }

        if !enabled && deviceID == connectedDeviceID {
            if let tracker = historyTrackers[deviceID], tracker.endActiveInterval() {
                saveHistoryNow(deviceID: deviceID)
            }
            isAudioOutputActive = false
            cancelCheckpointTimer()
        }

        indexFile.devices[idx].historyEnabled = enabled
        if !enabled {
            indexFile.devices[idx].historyPaused = false
        }
        devices = indexFile.devices
        persistIndex()
        updateAudioMonitoring()
        recomputePublishedState()
    }

    func setHistoryPaused(_ paused: Bool, for deviceID: String) {
        guard let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard indexFile.devices[idx].historyEnabled else { return }
        guard indexFile.devices[idx].historyPaused != paused else { return }

        if paused && deviceID == connectedDeviceID {
            if let tracker = historyTrackers[deviceID], tracker.endActiveInterval() {
                saveHistoryNow(deviceID: deviceID)
            }
            isAudioOutputActive = false
            cancelCheckpointTimer()
        }

        indexFile.devices[idx].historyPaused = paused
        devices = indexFile.devices
        persistIndex()
        updateAudioMonitoring()
        recomputePublishedState()
    }

    /// Called only by the visible panel. Never mark a different or previously selected headset.
    /// Short-circuits cheap preconditions before invoking `evaluateBattery` so stopped/sleeping/disconnected
    /// calls never trigger synchronous disk loads or mutate `storageError` (N-S3-03).
    func claimCalibrationNotice(for deviceID: String) -> Bool {
        guard let index = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return false }
        let alreadyShown = indexFile.devices[index].calibrationNoticeShown == true
        let connectedMatch = connectedDeviceID == deviceID
        let phase: BatteryCalibrationPhase?
        if !stopped && !isSampleMode && !isSleeping && connectedMatch && !alreadyShown {
            phase = evaluateBattery(for: deviceID).phase
        } else {
            phase = nil
        }
        guard BloodMetricsBridge.canClaimCalibrationNotice(
            stopped: stopped,
            sample: isSampleMode,
            sleeping: isSleeping,
            connectedMatch: connectedMatch,
            alreadyShown: alreadyShown,
            phase: phase
        ) else { return false }
        var updated = indexFile
        updated.devices[index].calibrationNoticeShown = true
        guard persistIndex(updated) else { return false }
        indexFile = updated
        devices = updated.devices
        return true
    }

    func setBatteryEnabled(_ enabled: Bool, for deviceID: String) {
        guard let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard indexFile.devices[idx].batteryEnabled != enabled else { return }

        if !enabled {
            batteryLearners[deviceID]?.splitRun(clearLiveFreshness: true)
        }
        indexFile.devices[idx].batteryEnabled = enabled
        if !enabled {
            indexFile.devices[idx].batteryPaused = false
        }
        devices = indexFile.devices
        persistIndex()
        updateBatteryTimers()
        recomputePublishedState()
    }

    func setBatteryPaused(_ paused: Bool, for deviceID: String) {
        guard let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) else { return }
        guard indexFile.devices[idx].batteryEnabled else { return }
        guard indexFile.devices[idx].batteryPaused != paused else { return }

        if paused {
            batteryLearners[deviceID]?.splitRun(clearLiveFreshness: false)
        }
        indexFile.devices[idx].batteryPaused = paused
        devices = indexFile.devices
        persistIndex()
        updateBatteryTimers()
        recomputePublishedState()
    }

    func hasHistoryData(for deviceID: String) -> Bool {
        ensureLoaded(deviceID: deviceID)
        return historyTrackers[deviceID]?.hasUnexpiredData == true
            || canClearProtected(.history(deviceID: deviceID))
    }

    func hasBatteryData(for deviceID: String) -> Bool {
        ensureLoaded(deviceID: deviceID)
        return batteryLearners[deviceID]?.hasUnexpiredData == true
            || canClearProtected(.battery(deviceID: deviceID))
    }

    private func canClearProtected(_ kind: MetricsDataKind) -> Bool {
        protectedFromOverwrite.contains(kind)
            || (storageError != nil && store?.protectionError(for: kind) != nil)
    }

    private func clearStoredData(_ kind: MetricsDataKind) -> Bool {
        guard let store, !isSampleMode else { return true }
        let priorError = store.protectionError(for: kind)
        do {
            let cleanupWarning: String?
            switch kind {
            case .history(let id): cleanupWarning = try store.clearHistory(deviceID: id)
            case .battery(let id): cleanupWarning = try store.clearBattery(deviceID: id)
            case .index: return false
            }
            // Canonical deletion succeeded! Clear in-memory records in the caller regardless of any
            // post-clear staging warning, while preserving genuine integrity protection if recovery
            // discovered a modified staging conflict (A-S3-23).
            if store.protectionError(for: kind) != nil {
                protectedFromOverwrite.insert(kind)
                storageError = cleanupWarning ?? store.lastError
                storageErrorKind = kind
            } else {
                protectedFromOverwrite.remove(kind)
                if let cleanupWarning {
                    storageError = cleanupWarning
                    storageErrorKind = kind
                } else if storageErrorKind == kind || (priorError != nil && storageError == priorError) {
                    storageError = store.remainingProtectionError
                    storageErrorKind = nil
                }
            }
            return true
        } catch {
            storageError = store.lastError ?? error.localizedDescription
            storageErrorKind = kind
            return false
        }
    }

    /// Cancels pending history saves and clears listening history only for `deviceID`.
    /// Preserves battery data, device opt-in settings, and Scenes.
    func clearHistory(for deviceID: String) {
        let wasActive = (deviceID == connectedDeviceID) && (historyTrackers[deviceID]?.isTrackingActiveInterval ?? false)
        guard clearStoredData(.history(deviceID: deviceID)) else { return }
        historyTrackers[deviceID]?.clear()
        if wasActive {
            // Re-anchor active interval from now if still actively playing, with zero backfilled time.
            _ = historyTrackers[deviceID]?.setOutputActive(true)
        }
        recomputePublishedState()
    }

    /// Cancels pending battery saves and clears battery samples only for `deviceID`.
    /// Preserves listening history, device opt-in settings, and Scenes.
    func clearBattery(for deviceID: String) {
        guard clearStoredData(.battery(deviceID: deviceID)) else { return }
        batteryLearners[deviceID]?.clear()
        recomputePublishedState()
    }

    /// Resets in-memory fixtures. Only available when `isSampleMode == true`.
    func resetSampleData() {
        guard isSampleMode else { return }
        loadSampleFixtures()
        recomputePublishedState()
    }

    // MARK: - Chart & Diagnostics Queries

    func historySummary(for period: HistoryPeriod, deviceID: String? = nil) -> HistorySummary {
        if let targetID = deviceID ?? activeDevice?.id {
            return historyTracker(for: targetID).summary(for: period)
        }
        return HistoryAggregator.summary(for: period, buckets: [], now: clock.now, timeZone: clock.timeZone)
    }

    func evaluateBattery(for deviceID: String? = nil) -> BatteryForecastEvaluation {
        guard let targetID = deviceID ?? connectedDeviceID ?? activeDevice?.id,
              let device = deviceRecord(for: targetID)
        else {
            return BatteryForecastEvaluation(
                label: nil,
                detail: nil,
                rangeHours: nil,
                suppressionReason: .optedOut,
                lastPercent: nil,
                isCharging: false,
                isFresh: false
            )
        }
        let learner = batteryLearner(for: targetID)
        return learner.evaluate(
            enabled: device.batteryEnabled,
            paused: device.batteryPaused,
            connected: targetID == connectedDeviceID
        )
    }

    /// Re-evaluates staleness and labels against the current clock (useful on panel open and in tests).
    func refreshDisplayState() {
        recomputePublishedState()
    }

    /// Enforces 12-month history and 30-day battery (including lastReading) retention on disk
    /// across all devices (loaded, unloaded, offline, paused, opted-out, and unselected) off MainActor.
    func enforceRetentionNow() async {
        triggerRetentionSweep()
        await waitForRetentionSweep()
    }

    func waitForRetentionSweep() async {
        await activeRetentionSweepTask?.value
    }

    /// Flushes any active listening checkpoint immediately (also useful in tests).
    @discardableResult
    func checkpointActiveHistory() -> Double {
        guard let deviceID = connectedDeviceID,
              let tracker = historyTrackers[deviceID],
              tracker.isTrackingActiveInterval
        else { return 0 }
        let added = tracker.checkpoint()
        if added > 0 {
            _ = tracker.pruneExpired()
            scheduleHistorySave(deviceID: deviceID)
            recomputePublishedState()
        }
        return added
    }

    // MARK: - Test / Diagnostics Inspection

    var isBatteryPollTimerScheduled: Bool {
        batteryPollTask != nil
    }

    var isHistoryCheckpointTimerScheduled: Bool {
        checkpointTask != nil
    }

    var pendingSaveCount: Int {
        store?.pendingSaveCount ?? 0
    }

    // MARK: - Internal Helpers

    private func disconnectInternal() {
        connectionGeneration &+= 1
        if let deviceID = connectedDeviceID {
            if let tracker = historyTrackers[deviceID], tracker.endActiveInterval() {
                saveHistoryNow(deviceID: deviceID)
            }
            batteryLearners[deviceID]?.splitRun(clearLiveFreshness: true)
            store?.flushPendingSaves(forDeviceID: deviceID)
        }
        connectedDeviceID = nil
        connectedRawAddress = nil
        isAudioOutputActive = false
        audioMonitor.stop()
        cancelCheckpointTimer()
        cancelBatteryTimers()
        recomputePublishedState()
    }

    private func handleAudioOutputActivityChanged(_ active: Bool) {
        guard !stopped, !isSleeping, let deviceID = connectedDeviceID else {
            isAudioOutputActive = false
            cancelCheckpointTimer()
            return
        }
        guard let device = deviceRecord(for: deviceID),
              device.historyEnabled,
              !device.historyPaused,
              historySupport.isSupported
        else {
            isAudioOutputActive = false
            cancelCheckpointTimer()
            return
        }

        let tracker = historyTracker(for: deviceID)
        isAudioOutputActive = active

        if active {
            _ = tracker.setOutputActive(true)
            startCheckpointTimer()
        } else {
            if tracker.endActiveInterval() {
                _ = tracker.pruneExpired()
                scheduleHistorySave(deviceID: deviceID)
            }
            cancelCheckpointTimer()
        }
        recomputePublishedState()
    }

    private func updateAudioMonitoring() {
        guard !stopped, !isSampleMode else { return }

        historySupport = audioMonitor.refreshSupportStatus()

        guard !isSleeping,
              historySupport.isSupported,
              let deviceID = connectedDeviceID,
              let rawAddress = connectedRawAddress,
              let device = deviceRecord(for: deviceID),
              device.historyEnabled,
              !device.historyPaused
        else {
            if let deviceID = connectedDeviceID,
               let tracker = historyTrackers[deviceID],
               tracker.endActiveInterval()
            {
                saveHistoryNow(deviceID: deviceID)
            }
            isAudioOutputActive = false
            audioMonitor.stop()
            cancelCheckpointTimer()
            return
        }

        if audioMonitor.isMonitoring {
            audioMonitor.revalidate()
        } else {
            audioMonitor.start(rawBluetoothAddress: rawAddress)
        }
    }

    private func startCheckpointTimer() {
        guard checkpointTask == nil else { return }
        let interval = checkpointInterval
        let gen = connectionGeneration
        checkpointTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, !self.stopped, self.connectionGeneration == gen else { break }
                guard self.isAudioOutputActive else { break }
                _ = self.checkpointActiveHistory()
            }
            // Cancellation clears the handle synchronously. A new task may already own it.
            if !Task.isCancelled, let self, self.connectionGeneration == gen {
                self.checkpointTask = nil
            }
        }
    }

    private func cancelCheckpointTimer() {
        checkpointTask?.cancel()
        checkpointTask = nil
    }

    private func updateBatteryTimers() {
        cancelBatteryTimers()
        guard !stopped,
              !isSampleMode,
              !isSleeping,
              let deviceID = connectedDeviceID,
              let device = deviceRecord(for: deviceID),
              device.batteryEnabled,
              !device.batteryPaused
        else { return }

        let gen = connectionGeneration
        let pollSeconds = batteryConfig.pollInterval
        if pollSeconds > 0 {
            batteryPollTask = Task { @MainActor [weak self] in
                while let self, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(pollSeconds))
                    guard !Task.isCancelled, !self.stopped, !self.isSleeping, self.connectionGeneration == gen else {
                        break
                    }
                    guard let currentID = self.connectedDeviceID,
                          let currentDevice = self.deviceRecord(for: currentID),
                          currentDevice.batteryEnabled,
                          !currentDevice.batteryPaused
                    else { break }
                    self.onRefreshBattery?()
                    self.recomputePublishedState()
                }
            }
        }

        // Schedule a one-shot staleness evaluation right after the display freshness window expires.
        if let untilStale = batteryLearners[deviceID]?.secondsUntilStale() {
            batteryFreshnessTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(untilStale + 0.05))
                guard let self, !Task.isCancelled, !self.stopped, self.connectionGeneration == gen else { return }
                self.recomputePublishedState()
            }
        }
    }

    private func cancelBatteryTimers() {
        onCancelBatteryRefresh?()
        batteryPollTask?.cancel()
        batteryPollTask = nil
        batteryFreshnessTask?.cancel()
        batteryFreshnessTask = nil
    }

    private func recomputePublishedState() {
        // 1. Today label for the panel row.
        let historyDeviceID = connectedDeviceID ?? selectedDeviceID ?? devices.first?.id
        let nextToday: String
        if let id = historyDeviceID,
           let device = deviceRecord(for: id),
           historySupport.isSupported,
           device.historyEnabled,
           !device.historyPaused
        {
            ensureLoaded(deviceID: id)
            let seconds = historyTrackers[id]?.todayTotalSeconds() ?? 0
            nextToday = MetricsDurationFormatter.shortDuration(seconds: seconds, showZero: false)
        } else {
            nextToday = ""
        }

        // 2. Battery label & detail for the panel header and HistoryView card.
        let evaluation = evaluateBattery(for: connectedDeviceID ?? selectedDeviceID ?? devices.first?.id)
        if todayLabel != nextToday { todayLabel = nextToday }
        if lastBatteryEvaluation != evaluation { lastBatteryEvaluation = evaluation }
        if batteryLabel != evaluation.label { batteryLabel = evaluation.label }
        if batteryDetail != evaluation.detail { batteryDetail = evaluation.detail }
        // History and Data also depend on dates and devices outside the panel summary.
        dataRevision &+= 1
    }

    // MARK: - Persistence Wiring

    private func loadFromDisk() {
        guard let store else { return }
        do {
            indexFile = try store.loadIndex()
            devices = indexFile.devices
            if selectedDeviceID == nil {
                selectedDeviceID = devices.first?.id
            }
            if let selected = selectedDeviceID {
                ensureLoaded(deviceID: selected)
            }
        } catch {
            protectedFromOverwrite.insert(.index)
            storageError = store.lastError ?? error.localizedDescription
            storageErrorKind = .index
        }
    }

    private func loadSampleFixtures() {
        let now = clock.now
        let device = MetricsSampleFixtures.makeDevice(now: now)
        indexFile = MetricsIndexFile(schemaVersion: MetricsIndexFile.currentSchemaVersion, nextAliasNumber: 2, devices: [device])
        devices = [device]
        connectedDeviceID = device.id
        selectedDeviceID = device.id

        let buckets = MetricsSampleFixtures.makeHistoryBuckets(now: now, timeZone: clock.timeZone)
        historyTrackers[device.id] = HistoryTracker(clock: clock, initialBuckets: buckets)

        let batteryFile = MetricsSampleFixtures.makeBatteryFile(now: now)
        batteryLearners[device.id] = BatteryLearner(
            clock: clock,
            config: batteryConfig,
            initialFile: batteryFile,
            treatInitialReadingAsFresh: true
        )
    }

    private func ensureDeviceRegistered(deviceID: String) {
        let now = clock.now
        if let idx = indexFile.devices.firstIndex(where: { $0.id == deviceID }) {
            indexFile.devices[idx].lastSeenAt = now
            devices = indexFile.devices
            persistIndex()
            return
        }

        // New real device: separate opt-ins default to false.
        let alias = "Headset \(indexFile.nextAliasNumber)"
        indexFile.nextAliasNumber += 1
        let record = MetricsDeviceRecord(
            id: deviceID,
            alias: alias,
            historyEnabled: false,
            historyPaused: false,
            batteryEnabled: false,
            batteryPaused: false,
            createdAt: now,
            lastSeenAt: now
        )
        indexFile.devices.append(record)
        devices = indexFile.devices
        persistIndex()
    }

    private func makeUniqueAlias(preferred: String, excluding deviceID: String) -> String {
        let existing = Set(indexFile.devices.filter { $0.id != deviceID }.map(\.alias))
        if !existing.contains(preferred) { return preferred }
        var suffix = 2
        while existing.contains("\(preferred) (\(suffix))") {
            suffix += 1
        }
        return "\(preferred) (\(suffix))"
    }

    private func deviceRecord(for deviceID: String) -> MetricsDeviceRecord? {
        indexFile.devices.first { $0.id == deviceID }
    }

    private func loadSelectedDeviceViews() {
        guard let selected = selectedDeviceID else { return }
        ensureLoaded(deviceID: selected)
    }

    private func ensureLoaded(deviceID: String) {
        var needsDeferredDiskPrune = false
        if historyTrackers[deviceID] == nil {
            let kind = MetricsDataKind.history(deviceID: deviceID)
            if let store, !isSampleMode, !protectedFromOverwrite.contains(kind) {
                do {
                    let file = try store.loadHistory(deviceID: deviceID)
                    let calendar = HistoryAggregator.gregorianCalendar(timeZone: clock.timeZone)
                    let (prunedFile, didPrune) = try MetricsStore.pruneHistoryFileChecked(file, relativeTo: clock.now, calendar: calendar)
                    if didPrune {
                        needsDeferredDiskPrune = true
                    }
                    // Initialize directly from already-checked buckets so no redundant second prune can fail silently (A-S3-01).
                    historyTrackers[deviceID] = HistoryTracker(clock: clock, prevalidatedBuckets: prunedFile.buckets)
                } catch let error as MetricsStoreError {
                    if error.isIntegrityFailure { protectedFromOverwrite.insert(kind) }
                    storageError = store.lastError ?? error.localizedDescription
                    storageErrorKind = kind
                    historyTrackers[deviceID] = HistoryTracker(clock: clock)
                } catch {
                    protectedFromOverwrite.insert(kind)
                    storageError = error.localizedDescription
                    storageErrorKind = kind
                    historyTrackers[deviceID] = HistoryTracker(clock: clock)
                }
            } else {
                historyTrackers[deviceID] = HistoryTracker(clock: clock)
            }
        }
        if batteryLearners[deviceID] == nil {
            let kind = MetricsDataKind.battery(deviceID: deviceID)
            if let store, !isSampleMode, !protectedFromOverwrite.contains(kind) {
                do {
                    let file = try store.loadBattery(deviceID: deviceID)
                    let (prunedFile, didPrune) = try MetricsStore.pruneBatteryFileChecked(
                        file,
                        retentionDays: batteryConfig.sampleRetentionDays,
                        relativeTo: clock.now
                    )
                    if didPrune {
                        needsDeferredDiskPrune = true
                    }
                    // Initialize directly from already-checked file so no redundant second prune can fail silently (A-S3-01).
                    batteryLearners[deviceID] = BatteryLearner(
                        clock: clock,
                        config: batteryConfig,
                        prevalidatedFile: prunedFile,
                        treatInitialReadingAsFresh: false
                    )
                } catch let error as MetricsStoreError {
                    if error.isIntegrityFailure { protectedFromOverwrite.insert(kind) }
                    storageError = store.lastError ?? error.localizedDescription
                    storageErrorKind = kind
                    batteryLearners[deviceID] = BatteryLearner(clock: clock, config: batteryConfig)
                } catch {
                    protectedFromOverwrite.insert(kind)
                    storageError = error.localizedDescription
                    storageErrorKind = kind
                    batteryLearners[deviceID] = BatteryLearner(clock: clock, config: batteryConfig)
                }
            } else {
                batteryLearners[deviceID] = BatteryLearner(clock: clock, config: batteryConfig)
            }
        }
        if needsDeferredDiskPrune && retentionLoopTask != nil {
            triggerRetentionSweep()
        }
    }

    private func historyTracker(for deviceID: String) -> HistoryTracker {
        ensureLoaded(deviceID: deviceID)
        return historyTrackers[deviceID]!
    }

    private func batteryLearner(for deviceID: String) -> BatteryLearner {
        ensureLoaded(deviceID: deviceID)
        return batteryLearners[deviceID]!
    }

    private func startRetentionScheduler() {
        guard !stopped, !isSampleMode, store != nil else { return }
        triggerRetentionSweep()
        let interval = retentionSweepInterval
        guard interval > .zero else { return }
        retentionLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !self.stopped else { return }
                await self.enforceRetentionNow()
            }
        }
    }

    private func triggerRetentionSweep() {
        guard !stopped, !isSampleMode, let store else { return }
        if activeRetentionSweepTask != nil {
            retentionSweepQueued = true
            return
        }
        // The worker drains requests and clears its own handle before any waiter resumes.
        activeRetentionSweepTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeRetentionSweepTask = nil }
            repeat {
                self.retentionSweepQueued = false
                await self.runRetentionSweepInternal(store: store)
            } while self.retentionSweepQueued && !self.stopped && !Task.isCancelled
        }
    }

    private func cancelRetentionTasks() {
        retentionSweepQueued = false
        retentionLoopTask?.cancel()
        retentionLoopTask = nil
        activeRetentionSweepTask?.cancel()
        activeRetentionSweepTask = nil
    }

    private func runRetentionSweepInternal(store: MetricsStore) async {
        guard !stopped else { return }
        var changed = false
        for (id, tracker) in historyTrackers where tracker.pruneExpired() {
            changed = true
            store.flushPendingSave(for: .history(deviceID: id))
        }
        for (id, learner) in batteryLearners where learner.pruneExpired() {
            changed = true
            store.flushPendingSave(for: .battery(deviceID: id))
        }
        if changed { recomputePublishedState() }

        // Read, prune and persist each existing file in one operation on the same
        // serial queue as normal writes and clears. Never write a stale memory snapshot.
        let result = await store.pruneFilesOnDisk(
            relativeTo: clock.now,
            calendar: HistoryAggregator.gregorianCalendar(timeZone: clock.timeZone),
            batteryRetentionDays: batteryConfig.sampleRetentionDays
        )
        guard !stopped else { return }
        if let first = result.fileErrors.first {
            storageError = first.message
            storageErrorKind = first.kind
        }
    }

    @discardableResult
    private func persistIndex(_ candidate: MetricsIndexFile? = nil) -> Bool {
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(.index) else { return false }
        do {
            let outcome = try store.commitIndexWithOutcome(candidate ?? indexFile)
            if candidate == nil { dirtyIndex = false }
            if let conflict = outcome.integrityConflict {
                // Canonical index commit succeeded, then final staging cleanup detected an integrity conflict:
                // preserve conflict protection AND report committed success so receipts like calibrationNoticeShown
                // are reconciled exactly once across current session and reopen (A-S3-27).
                protectedFromOverwrite.insert(.index)
                storageError = store.lastError ?? conflict.localizedDescription
                storageErrorKind = .index
            } else if let cleanupWarning = outcome.cleanupWarning {
                storageError = cleanupWarning
                storageErrorKind = .index
            }
            return true
        } catch let error as MetricsStoreError {
            if error.isIntegrityFailure {
                protectedFromOverwrite.insert(.index)
                dirtyIndex = false
            } else if candidate == nil {
                dirtyIndex = true
            }
            storageError = store.lastError ?? error.localizedDescription
            storageErrorKind = .index
            return false
        } catch {
            if candidate == nil { dirtyIndex = true }
            storageError = store.lastError ?? error.localizedDescription
            storageErrorKind = .index
            return false
        }
    }

    private func flushHistorySync(deviceID: String, generation: UInt64) -> Bool {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(kind), let tracker = historyTrackers[deviceID] else { return true }
        let calendar = HistoryAggregator.gregorianCalendar(timeZone: clock.timeZone)
        do {
            let buckets = try tracker.exportBucketsChecked(relativeTo: clock.now, calendar: calendar)
            let file = HistoryStoreFile(
                schemaVersion: HistoryStoreFile.currentSchemaVersion,
                buckets: buckets
            )
            if let warning = try store.persistHistorySync(file, deviceID: deviceID, generation: generation, removeIfEmpty: file.buckets.isEmpty),
               store.currentGeneration(for: kind) == generation {
                storageError = warning
                storageErrorKind = kind
            }
            return true
        } catch let error as MetricsStoreError {
            guard store.currentGeneration(for: kind) == generation else { return true }
            storageError = error.localizedDescription
            storageErrorKind = kind
            if error.isIntegrityFailure {
                protectedFromOverwrite.insert(kind)
                return true
            }
            return false
        } catch {
            guard store.currentGeneration(for: kind) == generation else { return true }
            storageError = error.localizedDescription
            storageErrorKind = kind
            return false
        }
    }

    private func flushBatterySync(deviceID: String, generation: UInt64) -> Bool {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(kind), let learner = batteryLearners[deviceID] else { return true }
        do {
            let file = try learner.exportFileChecked()
            let isEmpty = file.segments.isEmpty && file.lastReading == nil
            if let warning = try store.persistBatterySync(file, deviceID: deviceID, generation: generation, removeIfEmpty: isEmpty),
               store.currentGeneration(for: kind) == generation {
                storageError = warning
                storageErrorKind = kind
            }
            return true
        } catch let error as MetricsStoreError {
            guard store.currentGeneration(for: kind) == generation else { return true }
            storageError = error.localizedDescription
            storageErrorKind = kind
            if error.isIntegrityFailure {
                protectedFromOverwrite.insert(kind)
                return true
            }
            return false
        } catch {
            guard store.currentGeneration(for: kind) == generation else { return true }
            storageError = error.localizedDescription
            storageErrorKind = kind
            return false
        }
    }

    private func saveHistoryNow(deviceID: String) {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(kind), historyTrackers[deviceID] != nil else { return }
        store.cancelPendingSave(for: kind)
        let gen = store.bumpGeneration(for: kind)
        if !flushHistorySync(deviceID: deviceID, generation: gen) {
            store.retainDirtySave(kind: kind, generation: gen) { [weak self] nextGen in
                self?.flushHistorySync(deviceID: deviceID, generation: nextGen) ?? true
            }
        }
    }

    private func scheduleHistorySave(deviceID: String) {
        let kind = MetricsDataKind.history(deviceID: deviceID)
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(kind) else { return }
        store.scheduleSave(
            kind: kind,
            delay: saveDebounceDelay,
            asyncWrite: { [weak self] generation -> Bool in
                guard let self, !self.protectedFromOverwrite.contains(kind), let tracker = self.historyTrackers[deviceID] else { return true }
                let calendar = HistoryAggregator.gregorianCalendar(timeZone: self.clock.timeZone)
                do {
                    let buckets = try tracker.exportBucketsChecked(relativeTo: self.clock.now, calendar: calendar)
                    let file = HistoryStoreFile(
                        schemaVersion: HistoryStoreFile.currentSchemaVersion,
                        buckets: buckets
                    )
                    let (error, warning) = await store.persistHistoryAsync(file, deviceID: deviceID, generation: generation, removeIfEmpty: file.buckets.isEmpty)
                    if let error {
                        // Recheck generation immediately after awaiting so a stale failure from before an explicit
                        // clear or newer save cannot re-poison `protectedFromOverwrite` or `storageError` (A-S3-05).
                        guard store.currentGeneration(for: kind) == generation else { return true }
                        self.storageError = error.localizedDescription
                        self.storageErrorKind = kind
                        if error.isIntegrityFailure {
                            self.protectedFromOverwrite.insert(kind)
                            return true
                        }
                        return false
                    }
                    if let warning, store.currentGeneration(for: kind) == generation {
                        self.storageError = warning
                        self.storageErrorKind = kind
                    }
                    return true
                } catch {
                    guard store.currentGeneration(for: kind) == generation else { return true }
                    self.storageError = error.localizedDescription
                    self.storageErrorKind = kind
                    return false
                }
            },
            syncFlush: { [weak self] generation -> Bool in
                self?.flushHistorySync(deviceID: deviceID, generation: generation) ?? true
            }
        )
    }

    private func scheduleBatterySave(deviceID: String) {
        let kind = MetricsDataKind.battery(deviceID: deviceID)
        guard let store, !isSampleMode, !protectedFromOverwrite.contains(kind) else { return }
        store.scheduleSave(
            kind: kind,
            delay: saveDebounceDelay,
            asyncWrite: { [weak self] generation -> Bool in
                guard let self, !self.protectedFromOverwrite.contains(kind), let learner = self.batteryLearners[deviceID] else { return true }
                do {
                    let file = try learner.exportFileChecked()
                    let isEmpty = file.segments.isEmpty && file.lastReading == nil
                    let (error, warning) = await store.persistBatteryAsync(file, deviceID: deviceID, generation: generation, removeIfEmpty: isEmpty)
                    if let error {
                        // Recheck generation immediately after awaiting so a stale failure from before an explicit
                        // clear or newer save cannot re-poison `protectedFromOverwrite` or `storageError` (A-S3-05).
                        guard store.currentGeneration(for: kind) == generation else { return true }
                        self.storageError = error.localizedDescription
                        self.storageErrorKind = kind
                        if error.isIntegrityFailure {
                            self.protectedFromOverwrite.insert(kind)
                            return true
                        }
                        return false
                    }
                    if let warning, store.currentGeneration(for: kind) == generation {
                        self.storageError = warning
                        self.storageErrorKind = kind
                    }
                    return true
                } catch {
                    guard store.currentGeneration(for: kind) == generation else { return true }
                    self.storageError = error.localizedDescription
                    self.storageErrorKind = kind
                    return false
                }
            },
            syncFlush: { [weak self] generation -> Bool in
                self?.flushBatterySync(deviceID: deviceID, generation: generation) ?? true
            }
        )
    }

    private func installSleepWakeObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let sleepObs = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWillSleep() }
        }
        let wakeObs = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDidWake() }
        }
        sleepObserverBag.replace(with: [sleepObs, wakeObs])
    }
}

/// Thread-safe holder that unregisters NSWorkspace notification observers on explicit stop or deinit.
private final class WorkspaceObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    func replace(with newObservers: [NSObjectProtocol]) {
        removeAll()
        lock.lock()
        observers = newObservers
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = observers
        observers.removeAll()
        lock.unlock()
        guard !current.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for observer in current {
            center.removeObserver(observer)
        }
    }

    deinit {
        removeAll()
    }
}

/// No-op CoreAudio backend used exclusively in `sample: true` mode so sample previews never touch CoreAudio.
private final class SampleNoopAudioBackend: CoreAudioSystemBackend, @unchecked Sendable {
    func checkOutputActivitySupport() -> HistorySupportStatus { .supported }
    func allDevices() -> [CoreAudioDeviceInfo] { [] }
    func allProcessObjects() -> [AudioObjectID] { [] }
    func processOutputInfo(for processID: AudioObjectID) -> CoreAudioProcessOutputInfo? { nil }
    func addListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? { nil }
    func removeListener(_ token: CoreAudioListenerToken) {}
}
