import CoreAudio
import Foundation
import Testing
@testable import MuffleApp

@MainActor
@Suite("Listening history and CoreAudio output detection")
struct MetricsHistoryAndAudioTests {

    // MARK: - Calendar, Midnight, DST, Travel, and Monotonic Clock Tests

    @Test("The panel total and History ignore identical malformed hours and offsets")
    func invalidTodayBuckets() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-18T12:00:00Z"))
        let clock = FakeMetricsClock(now: now)
        let buckets = [(11, 0), (24, 0), (-1, 0), (12, Int.max), (10, Int.min)].map { hour, offset in
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 18, hour: hour, utcOffsetSeconds: offset),
                       seconds: 600)
        }
        let tracker = HistoryTracker(clock: clock, initialBuckets: buckets)
        #expect(tracker.todayTotalSeconds() == 600)
        #expect(tracker.snapshotBucketsIncludingActive().map(\.seconds) == [600])
    }

    @Test("History rejects malformed persisted dates and offsets before UTC arithmetic")
    func malformedBucketDates() throws {
        let valid = HourBucketKey(year: 2024, month: 2, day: 29, hour: 12, utcOffsetSeconds: 19_800)
        var invalid = valid
        invalid.year = 10_000
        invalid.day = 1
        try #require(invalid.utcStartDate == nil)
        var buckets = [HourBucket(key: valid, seconds: 60)]
        for extreme in [Int.min, Int.max] {
            invalid.year = extreme
            buckets.append(HourBucket(key: invalid, seconds: 60))
            var badOffset = valid
            badOffset.utcOffsetSeconds = extreme
            buckets.append(HourBucket(key: badOffset, seconds: 60))
        }
        let file = try JSONDecoder().decode(HistoryStoreFile.self,
            from: JSONEncoder().encode(HistoryStoreFile(buckets: buckets)))
        let now = try #require(ISO8601DateFormatter().date(from: "2024-02-29T06:30:00Z"))
        #expect(valid.utcStartDate == now)
        #expect(MetricsStore.pruneHistoryBuckets(file.buckets, relativeTo: now) == [buckets[0]])
    }

    @Test("Midnight crossing splits monotonic duration accurately across two civil days")
    func midnightCrossing() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        // 2026-12-18 23:45:00 UTC
        let start = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23, minute: 45))!
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 1000, timeZone: utc)
        let tracker = HistoryTracker(clock: clock)

        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 30 * 60) // 2026-12-19 00:15:00 UTC
        tracker.endActiveInterval()

        let buckets = tracker.buckets
        try #require(buckets.count == 2)
        #expect(buckets[0].key == HourBucketKey(year: 2026, month: 12, day: 18, hour: 23, utcOffsetSeconds: 0))
        #expect(abs(buckets[0].seconds - 900) < 0.01)
        #expect(buckets[1].key == HourBucketKey(year: 2026, month: 12, day: 19, hour: 0, utcOffsetSeconds: 0))
        #expect(abs(buckets[1].seconds - 900) < 0.01)
    }

    @Test("DST spring-forward skips the nonexistent 2 AM hour with zero lost seconds")
    func dstSpringForward() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ny
        // 2026-03-08 01:45:00 EST (-05:00); at 02:00 clocks spring forward to 03:00 EDT (-04:00)
        let start = cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 1, minute: 45))!
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 5000, timeZone: ny)
        let tracker = HistoryTracker(clock: clock)

        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 30 * 60) // 03:15:00 EDT
        tracker.endActiveInterval()

        let buckets = tracker.buckets
        try #require(buckets.count == 2)
        #expect(buckets[0].key == HourBucketKey(year: 2026, month: 3, day: 8, hour: 1, utcOffsetSeconds: -18_000))
        #expect(abs(buckets[0].seconds - 900) < 0.01)
        #expect(buckets[1].key == HourBucketKey(year: 2026, month: 3, day: 8, hour: 3, utcOffsetSeconds: -14_400))
        #expect(abs(buckets[1].seconds - 900) < 0.01)
    }

    @Test("DST fall-back keeps both 1 AM hours in distinct offset-aware buckets")
    func dstFallBack() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        // 2026-11-01 05:30:00Z = 01:30 EDT (-04:00); at 06:00:00Z clocks fall back to 01:00 EST (-05:00).
        let startUTC = Date(timeIntervalSince1970: 1_793_511_000) // 2026-11-01 05:30:00 UTC
        // Verify date is indeed 2026-11-01 01:30 EDT
        #expect(ny.secondsFromGMT(for: startUTC) == -14_400)
        #expect(ny.secondsFromGMT(for: startUTC.addingTimeInterval(3600)) == -18_000)

        let clock = FakeMetricsClock(now: startUTC, monotonicSeconds: 5000, timeZone: ny)
        let tracker = HistoryTracker(clock: clock)

        tracker.setOutputActive(true)
        // Listen for 60 minutes across the fall-back boundary: 30m in 01:00 EDT + 30m in 01:00 EST.
        clock.advanceBoth(seconds: 3600)
        tracker.endActiveInterval()

        let buckets = tracker.buckets
        try #require(buckets.count == 2)
        #expect(buckets[0].key == HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -14_400))
        #expect(abs(buckets[0].seconds - 1800) < 0.01)
        #expect(buckets[1].key == HourBucketKey(year: 2026, month: 11, day: 1, hour: 1, utcOffsetSeconds: -18_000))
        #expect(abs(buckets[1].seconds - 1800) < 0.01)

        // Day summary sums both offset-aware 1 AM buckets into the 00:00-04:00 bar.
        let summary = HistoryAggregator.summary(for: .day, buckets: buckets, now: clock.now, timeZone: ny)
        #expect(abs(summary.totalSeconds - 3600) < 0.01)
        let first = try #require(summary.bars.first)
        #expect(abs(first.seconds - 3600) < 0.01)
    }

    @Test("Timezone travel preserves offset-aware local buckets without collapsing hours")
    func timezoneTravel() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata")) // UTC+5:30 half-hour offset

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = ny
        let morningNY = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9, minute: 0))!
        let clock = FakeMetricsClock(now: morningNY, monotonicSeconds: 1000, timeZone: ny)
        let tracker = HistoryTracker(clock: clock)

        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 1800)
        tracker.endActiveInterval()

        // Travel to UTC+5:30; listen 20 minutes later in the evening local time.
        clock.timeZone = kolkata
        clock.advanceBoth(seconds: 600)
        tracker.setOutputActive(true)
        clock.advanceBoth(seconds: 1200)
        tracker.endActiveInterval()

        let offsets = Set(tracker.buckets.map(\.key.utcOffsetSeconds))
        #expect(offsets.contains(-18_000))
        #expect(offsets.contains(19_800))
        let total = tracker.buckets.reduce(0) { $0 + $1.seconds }
        #expect(abs(total - 3000) < 0.01)
    }

    @Test("Wall-clock forward and backward jumps never inflate or zero out monotonic duration")
    func wallClockJumpsUseMonotonicDuration() {
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_797_595_200) // 2026-12-18 12:00 UTC
        let clock = FakeMetricsClock(now: start, monotonicSeconds: 10_000, timeZone: utc)
        let tracker = HistoryTracker(clock: clock)

        // Forward wall-clock jump (+4 hours) during 120 seconds of real listening.
        tracker.setOutputActive(true)
        clock.advanceMonotonicOnly(seconds: 120)
        clock.advanceWallOnly(seconds: 4 * 3600 + 120)
        tracker.endActiveInterval()

        #expect(abs(tracker.buckets.reduce(0) { $0 + $1.seconds } - 120) < 0.01)

        // Backward wall-clock jump (-6 hours) during 180 seconds of real listening.
        tracker.setOutputActive(true)
        clock.advanceMonotonicOnly(seconds: 180)
        clock.advanceWallOnly(seconds: -6 * 3600)
        tracker.endActiveInterval()

        #expect(abs(tracker.buckets.reduce(0) { $0 + $1.seconds } - 300) < 0.01)
    }

    @Test("Restart never backfills gaps between persisted checkpoint and relaunch")
    func restartNeverBackfills() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let utc = TimeZone(secondsFromGMT: 0)!
        let clock = FakeMetricsClock(now: Date(timeIntervalSince1970: 1_797_595_200), monotonicSeconds: 1000, timeZone: utc)
        let backend = FakeCoreAudioBackend()
        let store = MetricsStore(baseDirectory: dir)

        let first = ListeningMetrics(store: store, clock: clock, audioBackend: backend, saveDebounceDelay: .zero)
        first.connect(address: "AA:BB:CC:DD:EE:01")
        let deviceID = try #require(first.devices.first?.id)
        first.setHistoryEnabled(true, for: deviceID)

        backend.devices = [
            CoreAudioDeviceInfo(id: 1, uid: "AA-BB-CC-DD-EE-01:output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 10, isRunningOutput: true, outputDeviceIDs: [1])
        ]
        backend.trigger(selector: kAudioHardwarePropertyDevices)
        await settleMainActor()

        // Checkpoint 10 minutes before a clean shutdown.
        clock.advanceBoth(seconds: 600)
        #expect(first.checkpointActiveHistory() == 600)
        await settleMainActor()
        first.stop()

        // 3 hours pass while app is not running.
        clock.advanceBoth(seconds: 3 * 3600)

        let second = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: clock, audioBackend: backend, saveDebounceDelay: .zero)
        defer { second.stop() }
        second.connect(address: "AA:BB:CC-DD-EE-01")
        await settleMainActor()

        // Only the 10 minutes before restart exist; 3-hour gap is never backfilled.
        #expect(second.todayLabel == "10m")
    }

    @Test("Day, Week, and Month aggregation formats totals and bars accurately")
    func periodAggregation() {
        let utc = TimeZone(secondsFromGMT: 0)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        // Wednesday 2026-12-16 14:00 UTC
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 14))!

        let buckets = [
            // Monday 14 Dec: 2h
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 14, hour: 10, utcOffsetSeconds: 0), seconds: 3600),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 14, hour: 11, utcOffsetSeconds: 0), seconds: 3600),
            // Wednesday 16 Dec (today): 30m in 08-12, 45m in 12-16
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 16, hour: 9, utcOffsetSeconds: 0), seconds: 1800),
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 16, hour: 13, utcOffsetSeconds: 0), seconds: 2700),
            // Earlier in December (3 Dec): 1h
            HourBucket(key: HourBucketKey(year: 2026, month: 12, day: 3, hour: 18, utcOffsetSeconds: 0), seconds: 3600),
        ]

        let day = HistoryAggregator.summary(for: .day, buckets: buckets, now: now, timeZone: utc)
        #expect(day.formattedTotal == "1h 15m")
        #expect(day.bars.map(\.seconds) == [0, 0, 1800, 2700, 0, 0])

        let week = HistoryAggregator.summary(for: .week, buckets: buckets, now: now, timeZone: utc)
        #expect(week.bars.map(\.tickLabel) == ["M", "T", "W", "T", "F", "S", "S"])
        #expect(week.formattedTotal == "3h 15m")
        #expect(week.bars.map(\.seconds) == [7200, 0, 4500, 0, 0, 0, 0])

        let month = HistoryAggregator.summary(for: .month, buckets: buckets, now: now, timeZone: utc)
        #expect(month.bars.map(\.tickLabel) == ["1-7", "8-14", "15-21", "22-28", "29-31"])
        #expect(month.formattedTotal == "4h 15m")
        #expect(month.bars.map(\.seconds) == [3600, 7200, 4500, 0, 0])
    }

    // MARK: - CoreAudio Filtering, Support Checks, & Listener Lifecycle

    @Test("Unsupported macOS 14.0/14.1 marks History unavailable, attaches zero listeners, and never substitutes connected hours")
    func unsupportedOSNeverSubstitutesConnectedHours() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        backend.supportStatus = .unsupported(reason: "Requires macOS 14.2 or later for output activity signals.")
        backend.devices = [
            CoreAudioDeviceInfo(id: 1, uid: "AA-BB-CC-DD-EE-FF:output", transportType: kAudioDeviceTransportTypeBluetooth, outputStreamCount: 1, isRunningSomewhere: true)
        ]

        let metrics = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: clock, audioBackend: backend)
        defer { metrics.stop() }

        #expect(!metrics.isHistorySupported)
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let deviceID = try #require(metrics.devices.first?.id)
        metrics.setHistoryEnabled(true, for: deviceID)
        await settleMainActor()

        // Advance 2 hours while connected.
        clock.advanceBoth(seconds: 7200)
        await settleMainActor()

        #expect(backend.activeListenerCount == 0)
        #expect(metrics.todayLabel.isEmpty)
        #expect(metrics.historySummary(for: .day).isEmpty)
    }

    @Test("CoreAudio route evaluator ignores input-only, idle, and ambiguous routes; deduplicates overlapping streams")
    func coreAudioRouteFiltering() {
        let targetHex = "aabbccddeeff"
        let headset = CoreAudioDeviceInfo(
            id: 10,
            uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1,
            isRunningSomewhere: true
        )
        let headsetMicOnly = CoreAudioDeviceInfo(
            id: 11,
            uid: "AA-BB-CC-DD-EE-FF:input",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 0,
            isRunningSomewhere: true
        )
        let builtIn = CoreAudioDeviceInfo(
            id: 20,
            uid: "BuiltInSpeakerDevice",
            transportType: kAudioDeviceTransportTypeBuiltIn,
            outputStreamCount: 1,
            isRunningSomewhere: true
        )
        let aggregate = CoreAudioDeviceInfo(
            id: 30,
            uid: "MultiOutput-AA-BB-CC-DD-EE-FF",
            transportType: kAudioDeviceTransportTypeAggregate,
            outputStreamCount: 2,
            isRunningSomewhere: true
        )

        let idleHeadset = CoreAudioDeviceInfo(
            id: 12,
            uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1,
            isRunningSomewhere: false
        )
        let leHeadset = CoreAudioDeviceInfo(
            id: 13, uid: "AA:BB:CC:DD:EE:FF", transportType: kAudioDeviceTransportTypeBluetoothLE,
            outputStreamCount: 1, isRunningSomewhere: true
        )
        let embeddedUID = CoreAudioDeviceInfo(
            id: 14, uid: "0aabbccddeeff1", transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1, isRunningSomewhere: true
        )
        func active(_ devices: [CoreAudioDeviceInfo], _ outputs: [AudioDeviceID]?, running: Bool = true) -> Bool {
            let process = CoreAudioProcessOutputInfo(id: 100, isRunningOutput: running, outputDeviceIDs: outputs)
            return CoreAudioRouteEvaluator(normalizedBluetoothAddress: targetHex, devices: devices)
                .confirmsOutput(in: [process])
        }
        #expect(!active([headset, headsetMicOnly], [10], running: false))
        #expect(!active([headsetMicOnly], [11]))
        #expect(!active([headset], nil))
        #expect(!active([headset], []))
        #expect(!active([headset, builtIn], [10, 20]))
        #expect(!active([aggregate], [30]))
        #expect(!active([embeddedUID], [14]))
        #expect(!active([idleHeadset], [12]))
        #expect(!active([headset, idleHeadset], [12]))
        #expect(active([headset, idleHeadset], [12, 10]))
        #expect(active([leHeadset], [13]))

        let overlapping = [
            CoreAudioProcessOutputInfo(id: 100, isRunningOutput: true, outputDeviceIDs: [10]),
            CoreAudioProcessOutputInfo(id: 101, isRunningOutput: true, outputDeviceIDs: [10]),
        ]
        let route = CoreAudioRouteEvaluator(normalizedBluetoothAddress: targetHex, devices: [headset, builtIn])
        #expect(route.confirmsOutput(in: overlapping))
    }

    @Test("A partial process registration retries only the missing listener on revalidation",
          arguments: [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyDevices])
    func partialProcessRegistration(missing: AudioObjectPropertySelector) async throws {
        let backend = FakeCoreAudioBackend(failOnce: missing)
        let monitor = CoreAudioOutputMonitor(backend: backend)
        defer { monitor.stop() }
        backend.devices = [
            CoreAudioDeviceInfo(id: 42, uid: "AA-BB-CC-DD-EE-FF:output", transportType: kAudioDeviceTransportTypeBluetooth,
                                outputStreamCount: 1, isRunningSomewhere: true)
        ]
        backend.processes = [CoreAudioProcessOutputInfo(id: 500, isRunningOutput: false, outputDeviceIDs: [])]
        monitor.start(rawBluetoothAddress: "AA:BB:CC:DD:EE:FF")
        let running = kAudioProcessPropertyIsRunningOutput
        let devices = kAudioProcessPropertyDevices
        func token(_ selector: AudioObjectPropertySelector) -> CoreAudioListenerToken? {
            backend.token(for: 500, selector: selector,
                          scope: selector == running ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeOutput)
        }
        let retained = missing == running ? devices : running
        let original = try #require(token(retained))
        #expect(token(missing) == nil)
        #expect(backend.activeListenerCount == 4)

        monitor.revalidate()
        let recovered = try #require(token(missing))
        monitor.revalidate()
        #expect(token(retained) == original)
        #expect(token(missing) == recovered)
        #expect(backend.activeListenerCount == 5)

        backend.processes = [CoreAudioProcessOutputInfo(id: 500, isRunningOutput: true, outputDeviceIDs: [42])]
        backend.trigger(selector: missing, objectID: 500)
        await settleMainActor()
        #expect(monitor.isOutputActive)
        backend.processes = []
        backend.trigger(selector: kAudioHardwarePropertyProcessObjectList)
        await settleMainActor()
        #expect(!monitor.isOutputActive)
        #expect(backend.activeListenerCount == 3)
        monitor.stop()
        #expect(backend.activeListenerCount == 0)
    }

    @Test("A cancelled checkpoint cannot clear the timer for immediately resumed output")
    func rapidOutputRestart() async throws {
        let backend = FakeCoreAudioBackend()
        let clock = FakeMetricsClock()
        let metrics = ListeningMetrics(store: nil, clock: clock, audioBackend: backend)
        defer { metrics.stop() }
        backend.devices = [
            CoreAudioDeviceInfo(id: 42, uid: "AA-BB-CC-DD-EE-FF:output", transportType: kAudioDeviceTransportTypeBluetooth,
                                outputStreamCount: 1, isRunningSomewhere: true)
        ]
        func output(_ active: Bool) {
            backend.processes = [CoreAudioProcessOutputInfo(id: 500, isRunningOutput: active, outputDeviceIDs: [42])]
            backend.trigger(selector: kAudioProcessPropertyIsRunningOutput, objectID: 500)
        }
        output(true)
        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let deviceID = try #require(metrics.connectedDeviceID)
        metrics.setHistoryEnabled(true, for: deviceID)
        await settleMainActor()
        try #require(metrics.isHistoryCheckpointTimerScheduled)

        // Queue both callbacks before the cancelled task can resume on the main actor.
        clock.advanceBoth(seconds: 15)
        output(false)
        output(true)
        await settleMainActor()
        #expect(metrics.isAudioOutputActive)
        #expect(metrics.isHistoryCheckpointTimerScheduled)
        clock.advanceBoth(seconds: 30)
        metrics.setHistoryEnabled(false, for: deviceID)
        #expect(!metrics.isHistoryCheckpointTimerScheduled)
        #expect(backend.activeListenerCount == 0)
        #expect(metrics.historySummary(for: .day, deviceID: deviceID).totalSeconds == 45)
    }

    @Test("Listener counts stay minimal while idle, drop to zero on pause/opt-out/sleep/disconnect, and reject stale callbacks")
    func listenerLifecycleAndStaleCallbackRejection() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let backend = FakeCoreAudioBackend()
        let headsetIdle = CoreAudioDeviceInfo(
            id: 42,
            uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1,
            isRunningSomewhere: false
        )
        let headsetRunning = CoreAudioDeviceInfo(
            id: 42,
            uid: "AA-BB-CC-DD-EE-FF:output",
            transportType: kAudioDeviceTransportTypeBluetooth,
            outputStreamCount: 1,
            isRunningSomewhere: true
        )
        backend.devices = [headsetIdle]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 500, isRunningOutput: false, outputDeviceIDs: [])
        ]

        let metrics = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: clock, audioBackend: backend, saveDebounceDelay: .zero)
        defer { metrics.stop() }

        // Before connect/opt-in: 0 listeners.
        #expect(backend.activeListenerCount == 0)

        metrics.connect(address: "AA:BB:CC:DD:EE:FF")
        let deviceID = try #require(metrics.devices.first?.id)
        // Still opted out: 0 listeners.
        #expect(backend.activeListenerCount == 0)

        // Opt in while headset is idle: only 2 listeners (Devices + DeviceIsRunningSomewhere), zero process listeners!
        metrics.setHistoryEnabled(true, for: deviceID)
        await settleMainActor()
        #expect(backend.activeListenerCount == 2)
        #expect(!backend.registeredSelectors.contains(kAudioHardwarePropertyProcessObjectList))
        #expect(!metrics.isHistoryCheckpointTimerScheduled)

        // Headset IO starts with confirmed output: process listeners attach + checkpoint timer starts.
        backend.devices = [headsetRunning]
        backend.processes = [
            CoreAudioProcessOutputInfo(id: 500, isRunningOutput: true, outputDeviceIDs: [42]),
            CoreAudioProcessOutputInfo(id: 501, isRunningOutput: true, outputDeviceIDs: [42]),
        ]
        backend.trigger(selector: kAudioDevicePropertyDeviceIsRunningSomewhere, objectID: 42)
        await settleMainActor()
        #expect(metrics.isAudioOutputActive)
        #expect(metrics.isHistoryCheckpointTimerScheduled)
        #expect(backend.activeListenerCount == 7)

        // Capture a handler before pause to simulate a late/stale callback firing after teardown.
        let capturedHandlers = backend.snapshotHandlers(for: kAudioProcessPropertyIsRunningOutput)
        #expect(capturedHandlers.count == 2)

        // Advance 5 minutes, then pause -> interval flushed, 0 listeners, checkpoint timer stopped.
        clock.advanceBoth(seconds: 300)
        metrics.setHistoryPaused(true, for: deviceID)
        await settleMainActor()
        #expect(backend.activeListenerCount == 0)
        #expect(!metrics.isAudioOutputActive)
        #expect(!metrics.isHistoryCheckpointTimerScheduled)

        // Fire stale queued callback while paused -> must be completely ignored!
        for (q, handler) in capturedHandlers {
            q.sync { handler() }
        }
        await settleMainActor()
        #expect(!metrics.isAudioOutputActive)
        #expect(backend.activeListenerCount == 0)

        // Resume -> revalidates and attaches listeners again.
        metrics.setHistoryPaused(false, for: deviceID)
        await settleMainActor()
        #expect(metrics.isAudioOutputActive)
        #expect(backend.activeListenerCount == 7)

        // Sleep -> ends interval, 0 listeners.
        clock.advanceBoth(seconds: 300)
        metrics.handleWillSleep()
        await settleMainActor()
        #expect(backend.activeListenerCount == 0)
        #expect(!metrics.isAudioOutputActive)

        // Wake while headset is now idle -> revalidates, attaches only 2 idle listeners.
        backend.devices = [headsetIdle]
        metrics.handleDidWake()
        await settleMainActor()
        #expect(backend.activeListenerCount == 2)
        #expect(!metrics.isAudioOutputActive)

        // Disconnect -> 0 listeners.
        metrics.connect(address: nil)
        await settleMainActor()
        #expect(backend.activeListenerCount == 0)

        // Total recorded time should be 5m + 5m = 10m (overlapping processes deduplicated to 1x).
        let summary = metrics.historySummary(for: .day, deviceID: deviceID)
        #expect(abs(summary.totalSeconds - 600) < 0.01)
    }
}
