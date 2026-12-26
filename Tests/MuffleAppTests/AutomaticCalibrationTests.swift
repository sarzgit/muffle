import Foundation
import Testing
import MuffleWire
@testable import MuffleApp

@MainActor
@Suite("Automatic battery calibration")
struct AutomaticCalibrationTests {
    private func seed(_ clock: FakeMetricsClock) -> BatteryStoreFile {
        BatteryStoreFile(segments: (1...3).map { day in
            DischargeSegment(recordedAt: clock.now.addingTimeInterval(-Double(4 - day) * 86400),
                             durationSeconds: 12_000, dropPercent: 10)
        })
    }

    private func forecast(_ learner: BatteryLearner) -> BatteryForecastEvaluation {
        learner.evaluate(enabled: true, paused: false, connected: true)
    }

    private func observe(_ learner: BatteryLearner, _ percent: Int, charging: Bool = false) {
        learner.record(BatteryObservation(percent: percent, charging: charging))
    }

    // A 20% starting point with the seeded rate predicts 3 to 4 hours to 10%.
    private func discharge(_ learner: BatteryLearner, _ clock: FakeMetricsClock,
                           step: Double = 1200, interrupt: (() -> Void)? = nil) {
        observe(learner, 20, charging: true)
        observe(learner, 20)
        for percent in (10...19).reversed() {
            clock.advanceBoth(seconds: step)
            observe(learner, percent)
            if percent == 16 { interrupt?() }
        }
    }

    @Test("Thirty points across short sessions show early hours without a low battery run")
    func earlyHours() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock)
        for start in [95, 90, 85] {
            observe(learner, start)
            for drop in 1...10 {
                clock.advanceBoth(seconds: 1200)
                observe(learner, start - drop)
                if start != 85 || drop < 10 {
                    #expect(forecast(learner).rangeHours == nil)
                }
            }
            if start != 85 {
                learner.splitRun(clearLiveFreshness: true)
                clock.advanceBoth(seconds: 3600)
            }
        }
        let result = forecast(learner)
        #expect(result.rangeHours == 21...22)
        #expect(result.label == "Early estimate · 21-22h until 10%")
        #expect(result.detail?.contains("Early estimate") == true)
        #expect(result.suppressionReason == nil)
        #expect(learner.segments.compactMap(\.calibrationCheck).isEmpty)
        #expect(learner.evaluate(enabled: false, paused: false, connected: true).rangeHours == nil)
        #expect(learner.evaluate(enabled: true, paused: true, connected: true).rangeHours == nil)
        #expect(learner.evaluate(enabled: true, paused: false, connected: false).rangeHours == nil)
        clock.advanceBoth(seconds: 1000)
        #expect(forecast(learner).rangeHours == nil)
        // A slightly faster observed group updates the bounds without reaching 10%.
        learner.splitRun(clearLiveFreshness: true)
        observe(learner, 75)
        for percent in (65...74).reversed() {
            clock.advanceBoth(seconds: 1080)
            observe(learner, percent)
        }
        observe(learner, 75, charging: true)
        #expect(forecast(learner).rangeHours == nil)
        observe(learner, 75)
        #expect(forecast(learner).rangeHours == 19...22)
        #expect(forecast(learner).label?.hasPrefix("Early estimate") == true)
        learner.clear()
        observe(learner, 75)
        #expect(forecast(learner).label == "Learning")
    }

    @Test("Impossible cached drops cannot count toward early estimates or calibration")
    func malformedDrops() throws {
        let clock = FakeMetricsClock()
        let invalid = [-1, 101, Int.max / 2 + 1, Int.max / 2 + 1, Int.max]
        let segments = invalid.map {
            DischargeSegment(recordedAt: clock.now, durationSeconds: 1200, dropPercent: $0,
                             calibrationCheck: BatteryHeldOutRun(predictedLowHours: 3, predictedHighHours: 4,
                                                                 actualHoursToEndpoint: 3.5))
        }
        let bytes = try JSONEncoder().encode(BatteryStoreFile(segments: segments))
        let cached = try JSONDecoder().decode(BatteryStoreFile.self, from: bytes)
        let learner = BatteryLearner(clock: clock, initialFile: cached)
        try #require(learner.segments.isEmpty)
        observe(learner, 75)
        #expect(forecast(learner).rangeHours == nil)
        #expect(forecast(learner).label == "Learning")
        let mixed = BatteryStoreFile(segments: segments + seed(clock).segments)
        learner.load(file: mixed)
        observe(learner, 70)
        #expect(learner.completedGroups().count == 3)
        #expect(forecast(learner).label == "Early estimate · 20h until 10%")
        #expect(forecast(learner).detail?.contains("0/5") == true)
    }

    @Test("Uneven gauge steps count toward thirty points without splitting a single reading")
    func unevenSteps() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock)
        observe(learner, 90)
        // Ten drops of 3 points, with ten minutes of flat polls between changes.
        for drop in 1...10 {
            clock.advanceBoth(seconds: 600)
            observe(learner, 90 - (drop - 1) * 3)
            clock.advanceBoth(seconds: 1800)
            observe(learner, 90 - drop * 3)
            if drop < 10 { #expect(forecast(learner).rangeHours == nil) }
        }
        #expect(forecast(learner).label == "Early estimate · 11-12h until 10%")
        learner.clear()
        observe(learner, 90)
        clock.advanceBoth(seconds: 600)
        observe(learner, 60)
        #expect(forecast(learner).rangeHours == nil)
    }

    @Test("Five independent checks promote the early estimate, survive restart and expire")
    func unlock() throws {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, initialFile: seed(clock))
        for count in 1...5 {
            discharge(learner, clock)
            #expect(forecast(learner).suppressionReason == .lowBattery)
            #expect(forecast(learner).detail?.contains("Calibration complete") == (count == 5))
            clock.advanceBoth(seconds: 600)
            observe(learner, 10)
            clock.advanceBoth(seconds: 600)
            observe(learner, 9)
            #expect(learner.segments.compactMap(\.calibrationCheck).count == count)
            observe(learner, 70, charging: true)
            observe(learner, 70)
            if count < 5 {
                #expect(forecast(learner).rangeHours == 20...20)
                #expect(forecast(learner).label == "Early estimate · 20h until 10%")
                #expect(forecast(learner).detail?.contains("\(count)/5") == true)
            }
        }
        #expect(forecast(learner).rangeHours == 20...20)
        #expect(forecast(learner).label == "20h until 10%")
        let data = try JSONEncoder().encode(learner.exportFile())
        let restored = BatteryLearner(clock: clock, initialFile: try JSONDecoder().decode(BatteryStoreFile.self, from: data))
        #expect(forecast(restored).rangeHours == nil)
        observe(restored, 70)
        #expect(forecast(restored).rangeHours == 20...20)
        clock.advanceBoth(seconds: 31 * 86400)
        #expect(restored.pruneExpired())
        #expect(restored.exportFile() == BatteryStoreFile())
        observe(restored, 70)
        #expect(forecast(restored).rangeHours == nil)
        restored.load(file: seed(clock))
        observe(restored, 70)
        #expect(forecast(restored).label == "Early estimate · 20h until 10%")
        learner.clear()
        #expect(learner.exportFile() == BatteryStoreFile())
    }

    @Test("Active checks keep their progress even when a new estimate would round below one hour")
    func progressToEndpoint() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, initialFile: seed(clock))
        for count in 0...1 {
            observe(learner, 20, charging: true)
            for percent in (11...20).reversed() {
                clock.advanceBoth(seconds: 1200)
                observe(learner, percent)
                let status = forecast(learner)
                #expect(status.detail?.contains("Calibrating \(count)/5 · Checking this run until 10%.") == true)
                if [11, 12, 14, 15].contains(percent) {
                    #expect(status.rangeHours == nil)
                    #expect(status.suppressionReason == .calibrationPending)
                    #expect(status.label == "Calibrating \(count)/5")
                } else {
                    #expect(status.rangeHours != nil)
                    #expect(status.suppressionReason == nil)
                    #expect(status.label?.hasPrefix("Early estimate") == true)
                }
            }
            clock.advanceBoth(seconds: 1200)
            observe(learner, 10)
            #expect(forecast(learner).suppressionReason == .lowBattery)
        }
    }

    @Test("A new check after a split counts only awake time since the new prediction")
    func restartInBand() throws {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, initialFile: seed(clock))
        observe(learner, 30)
        clock.advanceBoth(seconds: 1200)
        observe(learner, 29)
        learner.splitRun(clearLiveFreshness: true)
        clock.advanceWallOnly(seconds: 8 * 3600)
        observe(learner, 20)
        for percent in (10...19).reversed() {
            clock.advanceBoth(seconds: 1200)
            observe(learner, percent)
        }
        let checks = learner.segments.compactMap(\.calibrationCheck)
        #expect(checks.count == 1)
        let check = try #require(checks.first)
        #expect(check.predictedLowHours == 3 && check.predictedHighHours == 4)
        #expect(check.actualHoursToEndpoint == 12000.0 / 3600)
    }

    @Test("Sleep, pause, charging, invalid reads, long gaps, rebounds and restarts discard incomplete checks")
    func interrupted() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, initialFile: seed(clock))
        for index in 0..<6 {
            discharge(learner, clock) {
                switch index {
                case 0: learner.splitRun(clearLiveFreshness: true)
                case 1: observe(learner, 16, charging: true)
                case 2: observe(learner, 101)
                case 3: clock.advanceBoth(seconds: 3600)
                case 4: observe(learner, 17)
                default: learner.load(file: learner.exportFile())
                }
            }
        }
        observe(learner, 70)
        #expect(learner.segments.compactMap(\.calibrationCheck).isEmpty)
        #expect(forecast(learner).label?.hasPrefix("Early estimate") == true)
        #expect(forecast(learner).detail?.contains("0/5") == true)
    }

    @Test("Rolling accuracy unlocks, hides unreliable forecasts and recovers",
          arguments: [false, true])
    func rollingAccuracy(startCalibrated: Bool) {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock, initialFile: seed(clock))
        // A 30% start predicts 6-7 hours. The first run takes just under six,
        // the second just over seven. They must remain misses after retraining.
        func run(_ step: Double) {
            observe(learner, 30, charging: true)
            observe(learner, 30)
            for percent in (10...29).reversed() {
                clock.advanceBoth(seconds: step)
                observe(learner, percent)
            }
            observe(learner, 70)
        }
        if startCalibrated {
            for _ in 0..<5 { run(1200) }
            #expect(forecast(learner).rangeHours != nil)
        }
        run(1079)
        if startCalibrated { #expect(forecast(learner).rangeHours != nil) }
        run(1261)
        if !startCalibrated { for _ in 0..<3 { run(1200) } }
        let status = forecast(learner)
        #expect(status.rangeHours == nil)
        #expect(status.suppressionReason == .calibrationPending)
        #expect(status.label == "Rechecking · 3/5 accurate")
        #expect(status.detail?.contains("Rechecking · 3/5 accurate") == true)
        for _ in 0..<(startCalibrated ? 4 : 1) { run(1200) }
        #expect(forecast(learner).rangeHours == 17...22)
        #expect(learner.segments.compactMap(\.calibrationCheck).count == (startCalibrated ? 11 : 6))
    }

    @Test("Legacy samples train without counting as checks, and checks expire independently")
    func legacyAndExpiry() throws {
        let clock = FakeMetricsClock()
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let id = try store.deviceID(forRawAddress: "legacy-test")
        let url = store.batteryURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let segments = (1...3).map { day in
            let date = clock.now.addingTimeInterval(-Double(day) * 86_400).ISO8601Format()
            return #"{"recordedAt":"\#(date)","durationSeconds":12000,"dropPercent":10}"#
        }.reversed().joined(separator: ",")
        try Data(#"{"schemaVersion":1,"segments":[\#(segments)]}"#.utf8).write(to: url)
        let learner = BatteryLearner(clock: clock, initialFile: try store.loadBattery(deviceID: id))
        observe(learner, 70)
        #expect(forecast(learner).label == "Early estimate · 20h until 10%")
        #expect(learner.segments.compactMap(\.calibrationCheck).isEmpty)
        for _ in 0..<5 { discharge(learner, clock) }
        let file = learner.exportFile()
        let first = try #require(file.segments.first { $0.calibrationCheck != nil })
        clock.advanceBoth(seconds: first.recordedAt.addingTimeInterval(30 * 86400 + 1).timeIntervalSince(clock.now))
        let (kept, changed) = MetricsStore.pruneBatteryFile(file, relativeTo: clock.now)
        #expect(changed)
        #expect(kept.segments.compactMap(\.calibrationCheck).count == 4)
        observe(learner, 70)
        #expect(forecast(learner).label == "Early estimate · 20h until 10%")
        #expect(forecast(learner).detail?.contains("4/5") == true)
    }

    @Test("Default app learns from scratch per headset, persists, unlocks and clears offline")
    func perDevice() async throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let clock = FakeMetricsClock()
        func openMetrics() -> ListeningMetrics {
            ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: clock,
                             audioBackend: FakeCoreAudioBackend(), saveDebounceDelay: .seconds(60))
        }
        let metrics = openMetrics()
        await metrics.waitForRetentionSweep()
        metrics.connect(address: "AA:BB:CC:DD:EE:01")
        let id = try #require(metrics.devices.first?.id)
        metrics.setBatteryEnabled(true, for: id)
        func sample(_ value: Int, _ charging: Bool = false) {
            metrics.sampleBattery(Battery(percent: value, charging: charging))
        }
        // Three training groups end at 20%. The same reading starts a hidden check.
        sample(50)
        for percent in (10...49).reversed() {
            clock.advanceBoth(seconds: 1200)
            sample(percent)
        }
        for _ in 1..<5 {
            sample(20, true)
            sample(20)
            for percent in (10...19).reversed() {
                clock.advanceBoth(seconds: 1200)
                sample(percent)
            }
        }
        sample(70, true)
        #expect(metrics.batteryLabel == "Charging")
        sample(70)
        #expect(metrics.batteryLabel == "20h until 10%")
        metrics.stop()

        let reopened = openMetrics()
        defer { reopened.stop() }
        await reopened.waitForRetentionSweep()
        reopened.connect(address: "AA:BB:CC:DD:EE:02")
        let second = try #require(reopened.activeDevice?.id)
        #expect(second != id)
        reopened.setBatteryEnabled(true, for: second)
        reopened.sampleBattery(Battery(percent: 70, charging: false))
        #expect(reopened.batteryLabel == "Learning")
        reopened.connect(address: "AA:BB:CC:DD:EE:01")
        #expect(reopened.lastBatteryEvaluation.rangeHours == nil)
        reopened.sampleBattery(Battery(percent: 70, charging: false))
        #expect(reopened.batteryLabel == "20h until 10%")
        reopened.connect(address: nil)
        reopened.clearBattery(for: id)
        reopened.connect(address: "AA:BB:CC:DD:EE:01")
        reopened.sampleBattery(Battery(percent: 70, charging: false))
        #expect(reopened.batteryLabel == "Learning")
    }
}
