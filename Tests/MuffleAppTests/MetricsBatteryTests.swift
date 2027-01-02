import BloodBridge
import BloodMuffle
import Foundation
import MuffleWire
import Testing
@testable import MuffleApp

@MainActor
@Suite("Battery discharge learning and calibration gate")
struct MetricsBatteryTests {
    @Test("Suppression keeps the same full forecast and restoring the connection uses every discharge group")
    func forecastInputs() throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let reading = BatteryReadingRecord(percent: 80, charging: false, recordedAt: now)
        let history = (1...5).map { step in
            DischargeSegment(recordedAt: now.addingTimeInterval(Double(step - 5) * 3600),
                             durationSeconds: 3600, dropPercent: 10,
                             calibrationCheck: .init(predictedLowHours: 6, predictedHighHours: 8, actualHoursToEndpoint: 7))
        }
        let full = history.map(BloodMetricsBridge.toCSegmentForEvaluation)
        var config = try #require(BloodMetricsBridge.toCEvalConfigStrict(.default, hasPendingCheck: false))
        for enabled in [false, true] {
            for paused in [true, false] {
                for connected in [false, true] {
                    let expected = try full.withUnsafeBufferPointer { rows in
                        try BloodRuntime.call {
                            muffle_metrics_battery_evaluate(
                                rows.baseAddress!, rows.count, now.timeIntervalSinceReferenceDate,
                                enabled ? 1 : 0, paused ? 1 : 0, connected ? 1 : 0,
                                1, 80, 0, now.timeIntervalSinceReferenceDate, 1, 0, &config
                            )
                        }
                    }
                    let actual = try #require(BloodMetricsBridge.evaluateBattery(
                        segments: history, now: now, enabled: enabled, paused: paused, connected: connected,
                        lastReading: reading, liveAgeSeconds: 0, config: .default, hasPendingCheck: false
                    ))
                    #expect(withUnsafeBytes(of: actual) { Data($0) } == withUnsafeBytes(of: expected) { Data($0) })
                    if enabled && !paused && connected {
                        #expect(actual.is_calibrated == 1)
                        #expect(actual.completed_groups > 0)
                    }
                }
            }
        }
    }

    @Test("Invalid saved battery readings are dropped without losing usable discharge data",
          arguments: [-1, 0, 100, 101])
    func persistedBatteryPercent(percent: Int) {
        let clock = FakeMetricsClock()
        let segment = DischargeSegment(recordedAt: clock.now, durationSeconds: 600, dropPercent: 1)
        let reading = BatteryReadingRecord(percent: percent, charging: false, recordedAt: clock.now)
        let learner = BatteryLearner(clock: clock, initialFile: BatteryStoreFile(segments: [segment], lastReading: reading))
        let evaluation = learner.evaluate(enabled: true, paused: false, connected: false)
        let valid = percent == 0 || percent == 100
        #expect(evaluation.lastPercent == (valid ? percent : nil))
        #expect(learner.exportFile().lastReading == (valid ? reading : nil))
        #expect(learner.segments == [segment])
    }

    @Test("Flat 10-minute polls and 18-minute steps accumulate time once without double counting and reset freshness")
    func flatPollsAndSlowStepsNoDoubleCount() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, config: .default)

        // Start at 80%.
        learner.record(BatteryObservation(percent: 80, charging: false))
        // Flat 10-minute poll: unchanged 80% resets freshness and records 10m with 0 drop.
        clock.advanceBoth(seconds: 10 * 60)
        learner.record(BatteryObservation(percent: 80, charging: false))
        let evalAfterFlat = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(evalAfterFlat.isFresh)
        #expect(evalAfterFlat.label == "Learning")

        // 8 minutes later (18m total since start): drops 1% to 79%.
        clock.advanceBoth(seconds: 8 * 60)
        learner.record(BatteryObservation(percent: 79, charging: false))

        #expect(learner.segments.count == 2)
        let totalDuration = learner.segments.reduce(0) { $0 + $1.durationSeconds }
        let totalDrop = learner.segments.reduce(0) { $0 + $1.dropPercent }
        // Exact 18 minutes (1080s), NOT 10m + 18m = 28m!
        #expect(abs(totalDuration - 1080) < 0.01)
        #expect(totalDrop == 1)
    }

    @Test("Short sessions pool drops and eligible flat runs across disconnects without bridging gaps")
    func shortSessionsPoolWithoutBridgingGaps() {
        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()
        let learner = BatteryLearner(clock: clock, config: config)

        var percent = 95

        // Group 1: eligible flat 10m run + 5% in 55m + 5% in 55m = 10% in 2h (120m), separated by disconnects.
        learner.record(BatteryObservation(percent: percent, charging: false))
        clock.advanceBoth(seconds: 10 * 60)
        learner.record(BatteryObservation(percent: percent, charging: false)) // flat run (10m, 0%)
        learner.splitRun() // disconnect!
        clock.advanceBoth(seconds: 4 * 3600) // 4h gap while disconnected (must NOT be bridged)
        percent -= 3 // battery dropped while off/on phone; must NOT be counted

        learner.record(BatteryObservation(percent: percent, charging: false))
        clock.advanceBoth(seconds: 25 * 60)
        learner.record(BatteryObservation(percent: percent - 2, charging: false))
        clock.advanceBoth(seconds: 30 * 60)
        learner.record(BatteryObservation(percent: percent - 5, charging: false))
        percent -= 5
        learner.splitRun()
        clock.advanceBoth(seconds: 3 * 3600) // 3h disconnect gap

        learner.record(BatteryObservation(percent: percent, charging: false))
        clock.advanceBoth(seconds: 25 * 60)
        learner.record(BatteryObservation(percent: percent - 2, charging: false))
        clock.advanceBoth(seconds: 30 * 60)
        learner.record(BatteryObservation(percent: percent - 5, charging: false))

        learner.splitRun()
        clock.advanceBoth(seconds: 5 * 3600)
        percent = 80
        learner.record(BatteryObservation(percent: percent, charging: false))
        for _ in 0..<4 {
            clock.advanceBoth(seconds: 30 * 60)
            learner.record(BatteryObservation(percent: percent - 2, charging: false))
            percent -= 2
        }
        clock.advanceBoth(seconds: 24 * 60)
        learner.record(BatteryObservation(percent: percent - 2, charging: false)) // 10% in 2.4h -> 4.167%/h

        // Group 3: 10% across five 24m steps (2h total -> 5%/h).
        learner.splitRun()
        clock.advanceBoth(seconds: 5 * 3600)
        percent = 70
        learner.record(BatteryObservation(percent: percent, charging: false))
        for _ in 0..<5 {
            clock.advanceBoth(seconds: 24 * 60)
            percent -= 2
            learner.record(BatteryObservation(percent: percent, charging: false))
        }

        let groups = learner.completedGroups()
        #expect(groups.map(\.totalDurationSeconds) == [7200, 8640, 7200])
        #expect(groups.map(\.totalDropPercent) == [10, 10, 10])

        // At 60% (50 points to 10%), rates are 5%/h, 4.167%/h, 5%/h -> 10h to 12h.
        let eval = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(eval.rangeHours == 10...12)
        #expect(eval.label == "10-12h until 10%")
    }

    @Test("Sleep, charging, percentage increase, invalid flags, and large unobserved gaps split runs")
    func splitConditions() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, config: .default)

        // 1. Charging splits run.
        learner.record(BatteryObservation(percent: 80, charging: false))
        #expect(learner.hasActiveRun)
        clock.advanceBoth(seconds: 10 * 60)
        learner.record(BatteryObservation(percent: 80, charging: true))
        #expect(!learner.hasActiveRun)
        #expect(learner.segments.isEmpty)
        let chargingEval = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(chargingEval.label == "Charging")
        #expect(chargingEval.suppressionReason == .charging)

        // 2. Invalid flags or out-of-range percent splits run and does not update last reading.
        clock.advanceBoth(seconds: 60)
        learner.record(BatteryObservation(percent: 80, charging: false))
        #expect(learner.hasActiveRun)
        clock.advanceBoth(seconds: 5 * 60)
        learner.record(BatteryObservation(percent: 78, charging: false, validFlags: false))
        #expect(!learner.hasActiveRun)
        #expect(learner.lastReading?.percent == 80)
        #expect(learner.segments.isEmpty)

        // 3. Percentage increase splits run without negative drop.
        learner.record(BatteryObservation(percent: 75, charging: false))
        clock.advanceBoth(seconds: 10 * 60)
        learner.record(BatteryObservation(percent: 77, charging: false))
        #expect(learner.segments.isEmpty)
        #expect(learner.hasActiveRun) // fresh anchor at 77%

        // 4. Gap > maxUnobservedInterval (30m) splits run instead of bridging missing time.
        clock.advanceBoth(seconds: 45 * 60)
        learner.record(BatteryObservation(percent: 74, charging: false))
        #expect(learner.segments.isEmpty)
    }

    @Test("Stale post-learning reading suppresses forecast and recovers after fresh reply")
    func staleSuppressionAndRecovery() {
        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()

        let base = clock.now
        let file = BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-3 * 86_400), durationSeconds: 2.0 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 2.2 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 2.1 * 3600, dropPercent: 10),
            ],
            lastReading: nil
        )
        let learner = BatteryLearner(clock: clock, config: config, initialFile: file)

        learner.record(BatteryObservation(percent: 60, charging: false))
        let fresh = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(fresh.rangeHours != nil)
        #expect(fresh.isFresh)

        // Advance past 15-minute display freshness limit -> forecast suppressed!
        clock.advanceBoth(seconds: 16 * 60)
        let stale = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(stale.label == nil)
        #expect(stale.rangeHours == nil)
        #expect(stale.suppressionReason == .staleReading)
        #expect(stale.detail?.contains("60%") == true)
        #expect(stale.detail?.contains("Reading stale") == true)

        // Valid unchanged refresh reply resets freshness and restores forecast!
        learner.record(BatteryObservation(percent: 60, charging: false))
        let recovered = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(recovered.isFresh)
        #expect(recovered.rangeHours != nil)
        #expect(recovered.label != nil)
    }

    @Test("At or below 10% shows Low battery instead of a countdown")
    func lowBatteryEndpoint() {
        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()
        let learner = BatteryLearner(clock: clock, config: config)

        learner.record(BatteryObservation(percent: 10, charging: false))
        let at10 = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(at10.label == "Low battery")
        #expect(at10.suppressionReason == .lowBattery)

        clock.advanceBoth(seconds: 60)
        learner.record(BatteryObservation(percent: 5, charging: false))
        let at5 = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(at5.label == "Low battery")
    }

    @Test("Hides forecasts on >2x variation or range width exceeding half the midpoint")
    func hidesHighVariationAndWideRanges() {
        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()
        let base = clock.now

        // Case 1: >2x variation (10%/1h = 10%/h vs 10%/2.5h = 4%/h -> ratio 2.5 > 2.0)
        let highVarFile = BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-3 * 86_400), durationSeconds: 1.0 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 1.5 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 2.5 * 3600, dropPercent: 10),
            ],
            lastReading: nil
        )
        let highVar = BatteryLearner(clock: clock, config: config, initialFile: highVarFile)
        highVar.record(BatteryObservation(percent: 60, charging: false))
        let highVarEval = highVar.evaluate(enabled: true, paused: false, connected: true)
        #expect(highVarEval.label == nil)
        #expect(highVarEval.suppressionReason == .highVariation)

        // Case 2: <= 2x variation (1.8x), but width > 0.5 * midpoint (e.g. 10%/1h vs 10%/1.8h -> at 60%: 5-9h, width 4, midpoint 7, 4 > 3.5)
        let wideFile = BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-3 * 86_400), durationSeconds: 1.0 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 1.4 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 1.8 * 3600, dropPercent: 10),
            ],
            lastReading: nil
        )
        let wide = BatteryLearner(clock: clock, config: config, initialFile: wideFile)
        wide.record(BatteryObservation(percent: 60, charging: false))
        let wideEval = wide.evaluate(enabled: true, paused: false, connected: true)
        #expect(wideEval.label == nil)
        #expect(wideEval.suppressionReason == .excessiveUncertainty)
    }

    @Test("30-day data expiry resets expired groups instead of retaining old observations")
    func dataExpiryResetsGroups() {
        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()
        let base = clock.now

        // Group 1 spans day -29 (5%) and day -2 (5%); Groups 2 & 3 are recent.
        let file = BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-29 * 86_400), durationSeconds: 3600, dropPercent: 5),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 3600, dropPercent: 5),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400 + 3600), durationSeconds: 7200, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 7200, dropPercent: 10),
            ],
            lastReading: nil
        )
        let learner = BatteryLearner(clock: clock, config: config, initialFile: file)
        learner.record(BatteryObservation(percent: 60, charging: false))
        #expect(learner.completedGroups().count == 3)
        #expect(learner.evaluate(enabled: true, paused: false, connected: true).rangeHours != nil)

        // Advance 2 days so the -29d segment becomes 31 days old -> Group 1 is reset, leaving only 2 complete groups.
        clock.advanceBoth(seconds: 2 * 86_400)
        learner.record(BatteryObservation(percent: 60, charging: false))
        #expect(learner.completedGroups().count == 2)
        let afterExpiry = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(afterExpiry.label == "Learning")
        #expect(afterExpiry.suppressionReason == .learning(completedGroups: 2, requiredGroups: 3))
    }

    @Test("Early estimates use the same bounds and calibration requires 4/5 accurate checks")
    func calibrationGate() {
        let clock = FakeMetricsClock()
        let base = clock.now
        let file = BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-3 * 86_400), durationSeconds: 2.8 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 3.0 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 3.1 * 3600, dropPercent: 10),
            ],
            lastReading: nil
        )

        let unvalidated = BatteryLearner(clock: clock, config: .default, initialFile: file)
        unvalidated.record(BatteryObservation(percent: 62, charging: false))
        let early = unvalidated.evaluate(enabled: true, paused: false, connected: true)
        #expect(early.label == "Early estimate · 14-17h until 10%")
        #expect(early.rangeHours == 14...17)
        #expect(early.suppressionReason == nil)
        #expect(early.detail?.contains("62%") == true)
        #expect(early.detail?.contains("Calibrating 0/5") == true)

        // Failing report: only 3 of 5 actual times inside range -> does NOT pass.
        let failingAccuracy = BatteryCalibrationReport(runs: [
            BatteryHeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.0),
            BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 13, actualHoursToEndpoint: 11.5),
            BatteryHeldOutRun(predictedLowHours: 8, predictedHighHours: 10, actualHoursToEndpoint: 9.0),
            BatteryHeldOutRun(predictedLowHours: 12, predictedHighHours: 15, actualHoursToEndpoint: 19.0), // miss
            BatteryHeldOutRun(predictedLowHours: 16, predictedHighHours: 20, actualHoursToEndpoint: 11.0), // miss
        ])
        #expect(!failingAccuracy.passes)

        // Failing report: width > half midpoint on one run (10-18h -> width 8 > 7.0).
        let failingWidth = BatteryCalibrationReport(runs: [
            BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 18, actualHoursToEndpoint: 14.0),
            BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 13, actualHoursToEndpoint: 11.5),
            BatteryHeldOutRun(predictedLowHours: 8, predictedHighHours: 10, actualHoursToEndpoint: 9.0),
            BatteryHeldOutRun(predictedLowHours: 12, predictedHighHours: 15, actualHoursToEndpoint: 13.5),
            BatteryHeldOutRun(predictedLowHours: 16, predictedHighHours: 20, actualHoursToEndpoint: 18.0),
        ])
        #expect(!failingWidth.passes)

        // Passing report: 4 of 5 inside range and all widths <= midpoint/2 -> unlocks forecast.
        let passing = BatteryCalibrationReport(runs: [
            BatteryHeldOutRun(predictedLowHours: 14, predictedHighHours: 17, actualHoursToEndpoint: 15.0),
            BatteryHeldOutRun(predictedLowHours: 10, predictedHighHours: 13, actualHoursToEndpoint: 11.5),
            BatteryHeldOutRun(predictedLowHours: 8, predictedHighHours: 10, actualHoursToEndpoint: 9.0),
            BatteryHeldOutRun(predictedLowHours: 12, predictedHighHours: 15, actualHoursToEndpoint: 13.5),
            BatteryHeldOutRun(predictedLowHours: 16, predictedHighHours: 20, actualHoursToEndpoint: 21.0), // 1 miss allowed
        ])
        #expect(passing.passes)

        var validatedConfig = BatteryForecastConfig.default
        validatedConfig.calibration = .validated(passing)
        let validated = BatteryLearner(clock: clock, config: validatedConfig, initialFile: file)
        validated.record(BatteryObservation(percent: 62, charging: false))
        let published = validated.evaluate(enabled: true, paused: false, connected: true)
        #expect(published.label == "14-17h until 10%")
        #expect(published.rangeHours == 14...17)
    }

    @Test("Coalesced battery poll timer stops on pause, opt-out, sleep, disconnect, and stop")
    func pollTimerLifecycle() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.pollInterval = 0.08 // fast interval for deterministic test

        var refreshCount = 0
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            batteryConfig: config,
            saveDebounceDelay: .zero
        )
        metrics.onRefreshBattery = { refreshCount += 1 }
        defer { metrics.stop() }

        // Disconnected -> no poll timer.
        #expect(!metrics.isBatteryPollTimerScheduled)

        metrics.connect(address: "AA:BB:CC:11:22:33")
        let deviceID = try #require(metrics.devices.first?.id)
        // Opted out -> no poll timer.
        #expect(!metrics.isBatteryPollTimerScheduled)

        // Opt in -> poll timer starts and invokes onRefreshBattery.
        metrics.setBatteryEnabled(true, for: deviceID)
        #expect(metrics.isBatteryPollTimerScheduled)
        // The shared main actor may still be mounting a panel when the timer task starts.
        let deadline = ContinuousClock.now + .seconds(2)
        while refreshCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(refreshCount >= 1)

        // Pause -> timer stops, no further refreshes.
        metrics.setBatteryPaused(true, for: deviceID)
        #expect(!metrics.isBatteryPollTimerScheduled)
        let countAtPause = refreshCount
        try await Task.sleep(for: .milliseconds(120))
        await settleMainActor()
        #expect(refreshCount == countAtPause)

        // Resume -> timer restarts; sleep stops it; wake restarts and triggers one coalesced refresh.
        metrics.setBatteryPaused(false, for: deviceID)
        #expect(metrics.isBatteryPollTimerScheduled)
        metrics.handleWillSleep()
        #expect(!metrics.isBatteryPollTimerScheduled)

        let countBeforeWake = refreshCount
        metrics.handleDidWake()
        #expect(metrics.isBatteryPollTimerScheduled)
        #expect(refreshCount == countBeforeWake + 1)

        metrics.setBatteryEnabled(false, for: deviceID)
        #expect(!metrics.isBatteryPollTimerScheduled)
        metrics.setBatteryEnabled(true, for: deviceID)
        #expect(metrics.isBatteryPollTimerScheduled)

        // Disconnect -> stops timer.
        metrics.connect(address: nil)
        #expect(!metrics.isBatteryPollTimerScheduled)
        metrics.connect(address: "AA:BB:CC:11:22:33")
        #expect(metrics.isBatteryPollTimerScheduled)
        metrics.stop()
        #expect(!metrics.isBatteryPollTimerScheduled)
    }

    @Test("Sleep and wake invalidate live battery freshness until a new valid reading arrives, including delayed and failed refreshes")
    func sleepWakeInvalidatesLiveBatteryFreshness() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        var config = BatteryForecastConfig.default
        config.calibration = makeValidatedCalibration()

        // Seed 3 valid discharge groups so a fresh reading publishes a forecast.
        let seedStore = MetricsStore(baseDirectory: dir)
        let deviceID = try seedStore.deviceID(forRawAddress: "AA:BB:CC:44:55:66")
        let base = clock.now
        let device = MetricsDeviceRecord(
            id: deviceID,
            alias: "WH-1000XM6",
            historyEnabled: false,
            historyPaused: false,
            batteryEnabled: true,
            batteryPaused: false,
            createdAt: base.addingTimeInterval(-5 * 86_400),
            lastSeenAt: base
        )
        try seedStore.saveIndex(MetricsIndexFile(schemaVersion: 1, nextAliasNumber: 2, devices: [device]))
        try seedStore.saveBattery(BatteryStoreFile(
            segments: [
                DischargeSegment(recordedAt: base.addingTimeInterval(-3 * 86_400), durationSeconds: 2.0 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-2 * 86_400), durationSeconds: 2.2 * 3600, dropPercent: 10),
                DischargeSegment(recordedAt: base.addingTimeInterval(-1 * 86_400), durationSeconds: 2.1 * 3600, dropPercent: 10),
            ],
            lastReading: nil
        ), deviceID: deviceID)

        var invalidations = 0
        var refreshRequests = 0
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            batteryConfig: config,
            saveDebounceDelay: .zero
        )
        metrics.onInvalidateBatteryReads = { invalidations += 1 }
        metrics.onRefreshBattery = { refreshRequests += 1 }
        defer { metrics.stop() }

        metrics.connect(address: "AA:BB:CC:44:55:66")
        metrics.sampleBattery(Battery(percent: 60, charging: false))

        // Before sleep: fresh reading with active forecast.
        #expect(metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.rangeHours != nil)
        #expect(metrics.batteryLabel != nil)

        // 1. Sleep immediately invalidates live freshness and suppresses the forecast.
        clock.advanceBoth(seconds: 2 * 60)
        metrics.handleWillSleep()
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.suppressionReason == .staleReading)
        #expect(metrics.lastBatteryEvaluation.rangeHours == nil)
        #expect(metrics.batteryLabel == nil)
        #expect(metrics.batteryDetail?.contains("Reading stale") == true)

        // Simulate 8 hours asleep: wall clock advances 8h while CLOCK_UPTIME_RAW stays paused.
        clock.advanceWallOnly(seconds: 8 * 3600)

        // A late battery notification while asleep is ignored and never restores freshness.
        metrics.sampleBattery(Battery(percent: 58, charging: false))
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.lastPercent == 60)
        #expect(metrics.batteryLabel == nil)

        // 2. Wake requests a refresh, but while refresh is delayed, reading stays stale even though monotonic time < 15m.
        let beforeWakeRefreshes = refreshRequests
        metrics.handleDidWake()
        #expect(invalidations == 2)
        #expect(refreshRequests == beforeWakeRefreshes + 1)
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.suppressionReason == .staleReading)
        #expect(metrics.lastBatteryEvaluation.rangeHours == nil)
        #expect(metrics.batteryLabel == nil)
        #expect(metrics.batteryDetail?.contains("Updated 8h ago") == true)
        #expect(metrics.batteryDetail?.contains("Reading stale") == true)

        // Even after 2 minutes awake waiting on a delayed refresh, freshness must remain invalidated.
        clock.advanceBoth(seconds: 2 * 60)
        metrics.refreshDisplayState()
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.suppressionReason == .staleReading)
        #expect(metrics.batteryLabel == nil)

        // 3. Failed refresh (invalid flags, out-of-range reading, or explicit invalidation) keeps state stale.
        metrics.recordBatteryObservation(BatteryObservation(percent: 55, charging: false, validFlags: false))
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.lastPercent == 60)
        #expect(metrics.batteryLabel == nil)

        metrics.invalidateBatterySample()
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.suppressionReason == .staleReading)
        #expect(metrics.batteryLabel == nil)

        // 4. A new valid reading after wake (even unchanged percentage) restores freshness and forecast without bridging sleep.
        metrics.sampleBattery(Battery(percent: 60, charging: false))
        #expect(metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.rangeHours != nil)
        #expect(metrics.batteryLabel != nil)
        #expect(metrics.batteryDetail?.contains("Updated just now") == true)

        // Subsequent post-wake drop records only post-wake awake duration (10m), never the 8h sleep gap.
        clock.advanceBoth(seconds: 10 * 60)
        metrics.sampleBattery(Battery(percent: 59, charging: false))
        metrics.stop()
        let persisted = try MetricsStore(baseDirectory: dir).loadBattery(deviceID: deviceID)
        let lastSeg = try #require(persisted.segments.last)
        #expect(abs(lastSeg.durationSeconds - 600) < 0.01)
        #expect(lastSeg.dropPercent == 1)
    }

    @Test("Wake without prior willSleep still invalidates live battery freshness until a new valid reading arrives")
    func wakeAloneInvalidatesLiveBatteryFreshness() throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = FakeMetricsClock()
        let metrics = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: clock,
            audioBackend: FakeCoreAudioBackend(),
            saveDebounceDelay: .zero
        )
        defer { metrics.stop() }

        metrics.connect(address: "AA:BB:CC:77:88:99")
        let deviceID = try #require(metrics.devices.first?.id)
        metrics.setBatteryEnabled(true, for: deviceID)
        metrics.sampleBattery(Battery(percent: 72, charging: false))
        #expect(metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.batteryLabel == "Learning")

        // Wake directly without handleWillSleep and with no reply from onRefreshBattery.
        clock.advanceWallOnly(seconds: 3 * 3600)
        metrics.handleDidWake()
        #expect(!metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.lastBatteryEvaluation.suppressionReason == .staleReading)
        #expect(metrics.batteryLabel == nil)

        // Restores only when a new valid post-wake reading arrives.
        metrics.sampleBattery(Battery(percent: 71, charging: false))
        #expect(metrics.lastBatteryEvaluation.isFresh)
        #expect(metrics.batteryLabel == "Learning")
    }

    @Test("BatteryLearner drops expired lastReading (>30 days) on load, pruneExpired, and evaluate")
    func batteryLearnerExpiresLastReading() {
        let clock = FakeMetricsClock()
        let base = clock.now

        // 1. Loading a file with an already-expired lastReading clears it immediately.
        let expiredFile = BatteryStoreFile(
            segments: [],
            lastReading: BatteryReadingRecord(percent: 55, charging: false, recordedAt: base.addingTimeInterval(-31 * 86_400))
        )
        let loaded = BatteryLearner(clock: clock, config: .default, initialFile: expiredFile, treatInitialReadingAsFresh: true)
        #expect(loaded.lastReading == nil)
        #expect(!loaded.hasUnexpiredData)
        #expect(loaded.evaluate(enabled: true, paused: false, connected: true).lastPercent == nil)

        // 2. Advancing clock past 30 days hides and prunes a previously recorded lastReading.
        let live = BatteryLearner(clock: clock, config: .default)
        live.record(BatteryObservation(percent: 82, charging: false))
        #expect(live.lastReading?.percent == 82)
        clock.advanceBoth(seconds: 31 * 86_400)

        let evalBeforePrune = live.evaluate(enabled: true, paused: false, connected: false)
        #expect(evalBeforePrune.lastPercent == nil)
        #expect(!live.hasUnexpiredData)

        #expect(live.pruneExpired())
        #expect(live.lastReading == nil)
        #expect(live.exportFile().lastReading == nil)
    }
}
