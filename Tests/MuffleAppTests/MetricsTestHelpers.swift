import CoreAudio
import Foundation
import Testing
@testable import MuffleApp

/// Controllable clock for testing midnight crossings, DST transitions, travel,
/// wall-clock jumps, and monotonic awake intervals deterministically.
@MainActor
final class FakeMetricsClock: MetricsClock {
    var now: Date
    var monotonicSeconds: Double
    var timeZone: TimeZone

    init(
        now: Date = Date(timeIntervalSince1970: 1_797_595_200), // 2026-12-18 12:00:00 UTC
        monotonicSeconds: Double = 10_000,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!
    ) {
        self.now = now
        self.monotonicSeconds = monotonicSeconds
        self.timeZone = timeZone
    }

    func advanceBoth(seconds: Double) {
        now = now.addingTimeInterval(seconds)
        monotonicSeconds += seconds
    }

    func advanceWallOnly(seconds: Double) {
        now = now.addingTimeInterval(seconds)
    }

    func advanceMonotonicOnly(seconds: Double) {
        monotonicSeconds += seconds
    }
}

/// Deterministic CoreAudio HAL fake that tracks exact listener registrations,
/// supports injecting stale/queued events, and simulates macOS 14.0/14.1 vs 14.2+.
final class FakeCoreAudioBackend: CoreAudioSystemBackend, @unchecked Sendable {
    private struct ListenerEntry {
        let objectID: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let queue: DispatchQueue
        let handler: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var _supportStatus: HistorySupportStatus = .supported
    private var _devices: [CoreAudioDeviceInfo] = []
    private var _processes: [CoreAudioProcessOutputInfo] = []
    private var _processInfoQueries: [AudioObjectID] = []
    private var nextTokenID: UInt64 = 1
    private var listeners: [CoreAudioListenerToken: ListenerEntry] = [:]
    private var failure: AudioObjectPropertySelector?

    init(failOnce selector: AudioObjectPropertySelector? = nil) {
        failure = selector
    }

    var supportStatus: HistorySupportStatus {
        get { lock.withLock { _supportStatus } }
        set { lock.withLock { _supportStatus = newValue } }
    }

    var devices: [CoreAudioDeviceInfo] {
        get { lock.withLock { _devices } }
        set { lock.withLock { _devices = newValue } }
    }

    var processes: [CoreAudioProcessOutputInfo] {
        get { lock.withLock { _processes } }
        set { lock.withLock { _processes = newValue } }
    }

    var activeListenerCount: Int {
        lock.withLock { listeners.count }
    }

    var registeredSelectors: [AudioObjectPropertySelector] {
        lock.withLock { listeners.values.map(\.selector) }
    }

    func token(for objectID: AudioObjectID, selector: AudioObjectPropertySelector,
               scope: AudioObjectPropertyScope) -> CoreAudioListenerToken? {
        lock.withLock {
            listeners.first { _, entry in
                entry.objectID == objectID && entry.selector == selector && entry.scope == scope
            }?.key
        }
    }

    func checkOutputActivitySupport() -> HistorySupportStatus {
        lock.withLock { _supportStatus }
    }

    func allDevices() -> [CoreAudioDeviceInfo] {
        lock.withLock { _devices }
    }

    func allProcessObjects() -> [AudioObjectID] {
        lock.withLock { _processes.map(\.id) }
    }

    var processInfoQueries: [AudioObjectID] {
        lock.withLock { _processInfoQueries }
    }

    func resetProcessInfoQueries() {
        lock.withLock { _processInfoQueries.removeAll() }
    }

    func processOutputInfo(for processID: AudioObjectID) -> CoreAudioProcessOutputInfo? {
        lock.withLock {
            _processInfoQueries.append(processID)
            return _processes.first { $0.id == processID }
        }
    }

    func addListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        lock.withLock {
            if failure == selector {
                failure = nil
                return nil
            }
            let token = CoreAudioListenerToken(id: nextTokenID)
            nextTokenID &+= 1
            listeners[token] = ListenerEntry(
                objectID: objectID,
                selector: selector,
                scope: scope,
                queue: queue,
                handler: handler
            )
            return token
        }
    }

    func removeListener(_ token: CoreAudioListenerToken) {
        _ = lock.withLock { listeners.removeValue(forKey: token) }
    }

    /// Fires all active listeners matching `selector` (and optional `objectID`) synchronously on their queue.
    func trigger(selector: AudioObjectPropertySelector, objectID: AudioObjectID? = nil) {
        let matching: [ListenerEntry] = lock.withLock {
            listeners.values.filter { entry in
                entry.selector == selector && (objectID == nil || entry.objectID == objectID)
            }
        }
        for entry in matching {
            entry.queue.sync {
                entry.handler()
            }
        }
    }

    /// Captures currently registered handler closures so tests can fire them AFTER teardown
    /// to simulate in-flight stale CoreAudio callbacks.
    func snapshotHandlers(for selector: AudioObjectPropertySelector) -> [(DispatchQueue, @Sendable () -> Void)] {
        lock.withLock {
            listeners.values
                .filter { $0.selector == selector }
                .map { ($0.queue, $0.handler) }
        }
    }
}

func makeTempMetricsDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("muffle-metrics-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@MainActor
func settleMainActor() async {
    for _ in 0..<25 {
        await Task.yield()
    }
}

func makeValidatedCalibration() -> BatteryCalibrationStatus {
    .validated(BatteryCalibrationReport(runs: [
        BatteryHeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.2),
        BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 13, actualHoursToEndpoint: 11.4),
        BatteryHeldOutRun(predictedLowHours: 8, predictedHighHours: 10, actualHoursToEndpoint: 9.1),
        BatteryHeldOutRun(predictedLowHours: 12, predictedHighHours: 15, actualHoursToEndpoint: 13.8),
        BatteryHeldOutRun(predictedLowHours: 16, predictedHighHours: 20, actualHoursToEndpoint: 18.0),
    ]))
}
