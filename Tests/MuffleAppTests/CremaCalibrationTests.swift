import AppKit
import MuffleLink
import MuffleWire
import SwiftUI
import Testing
@testable import MuffleApp

@MainActor
@Suite("Crema calibration")
struct CremaCalibrationTests {
    private func samples(_ clock: FakeMetricsClock, checks: Int, misses: Int = 0) -> BatteryStoreFile {
        BatteryStoreFile(segments: (0..<max(3, checks)).map { index in
            let check = BatteryHeldOutRun(predictedLowHours: 3, predictedHighHours: 4,
                                          actualHoursToEndpoint: index < misses ? 5 : 3.5)
            return DischargeSegment(recordedAt: clock.now.addingTimeInterval(Double(index - 6) * 12_000),
                                    durationSeconds: 12_000, dropPercent: 10,
                                    calibrationCheck: index < checks ? check : nil)
        })
    }

    @Test func progressAndFailedChecks() {
        let clock = FakeMetricsClock()
        let learner = BatteryLearner(clock: clock)
        func current() -> BatteryForecastEvaluation {
            learner.evaluate(enabled: true, paused: false, connected: true)
        }
        learner.record(BatteryObservation(percent: 82, charging: false))
        #expect(current().indicator == .learning)
        #expect(current().progressSteps?.done == 0)
        #expect(current().progressSteps?.total == 3)
        #expect(current().rangeHours == nil)
        for completed in 0..<5 {
            learner.load(file: samples(clock, checks: completed))
            learner.record(BatteryObservation(percent: 70, charging: false))
            #expect(current().indicator == .calibrating(completed))
            #expect(current().progressSteps?.done == completed)
            #expect(current().progressSteps?.total == 5)
            #expect(current().label == "Early estimate · 20h until 10%")
        }
        learner.load(file: samples(clock, checks: 5, misses: 2))
        learner.record(BatteryObservation(percent: 70, charging: false))
        #expect(current().indicator == .rechecking)
        #expect(current().progressTitle.contains("3/5 accurate"))
        #expect(current().progressSteps == nil)
        #expect(current().rangeHours == nil)
        learner.load(file: samples(clock, checks: 5, misses: 1))
        learner.record(BatteryObservation(percent: 70, charging: false))
        #expect(current().indicator == .calibrated)
        #expect(current().detail?.contains("Calibration complete") == true)
        #expect(current().rangeHours == 20...20)
        #expect(learner.evaluate(enabled: true, paused: true, connected: true).indicator == .paused)
        #expect(learner.evaluate(enabled: false, paused: false, connected: true).indicator == nil)
        #expect(learner.evaluate(enabled: true, paused: false, connected: false).indicator == nil)
        clock.advanceBoth(seconds: 901)
        #expect(current().indicator == nil)
        #expect(current().rangeHours == nil)
    }

    @Test func legacyHeadsetPreferencesStartWithoutANoticeReceipt() throws {
        let legacy = Data("""
        {"schemaVersion":1,"nextAliasNumber":2,"devices":[{"id":"headset","alias":"Headset 1",
        "historyEnabled":true,"historyPaused":false,"batteryEnabled":true,"batteryPaused":true,
        "createdAt":0,"lastSeenAt":100}]}
        """.utf8)
        let index = try JSONDecoder().decode(MetricsIndexFile.self, from: legacy)
        let device = try #require(index.devices.first)
        #expect(device.calibrationNoticeShown == nil)
        #expect(device.batteryEnabled && device.batteryPaused && device.historyEnabled)
    }

    @Test func noticeWaitsForTheActivePanelAndFollowsTheHeadset() async throws {
        let root = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeMetricsClock()
        let store = MetricsStore(baseDirectory: root)
        let addresses = ["11:22:33:44:55:66", "11:22:33:44:55:77"]
        let a = try store.deviceID(forRawAddress: addresses[0])
        let b = try store.deviceID(forRawAddress: addresses[1])
        try store.saveBattery(samples(clock, checks: 4), deviceID: a)
        try store.saveBattery(samples(clock, checks: 5), deviceID: b)
        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics)
        defer { controls.stop() }
        model.connect()
        for _ in 0..<60 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)
        metrics.connect(address: addresses[0])
        metrics.setBatteryEnabled(true, for: a)
        metrics.recordBatteryObservation(.init(percent: 20, charging: false))
        #expect(metrics.lastBatteryEvaluation.phase == .calibrating(completed: 4, checking: true))
        #expect(!metrics.claimCalibrationNotice(for: a))
        for percent in (10...19).reversed() {
            clock.advanceBoth(seconds: 1200)
            metrics.recordBatteryObservation(.init(percent: percent, charging: false))
        }
        #expect(metrics.lastBatteryEvaluation.rangeHours == nil)
        #expect(metrics.lastBatteryEvaluation.indicator == .calibrated)
        #expect(controls.calibrationNoticeDevice == nil)
        controls.panel.presented = true
        controls.panel.headerVisible = true
        controls.panel.update(visible: true, key: false, appActive: true)
        #expect(controls.calibrationNoticeDevice == nil)
        controls.panel.update(visible: true, key: true, appActive: true)
        controls.setLocked(true)
        #expect(controls.calibrationNoticeDevice == nil)
        controls.setLocked(false)
        #expect(controls.calibrationNoticeDevice == a)
        metrics.setBatteryPaused(true, for: a)
        #expect(controls.calibrationNoticeDevice == nil)
        #expect(!metrics.claimCalibrationNotice(for: a))
        metrics.setBatteryPaused(false, for: a)
        metrics.connect(address: addresses[1])
        #expect(!metrics.claimCalibrationNotice(for: a))
        metrics.setBatteryEnabled(true, for: b)
        #expect(!metrics.claimCalibrationNotice(for: b))
        metrics.recordBatteryObservation(.init(percent: 80, charging: true))
        #expect(controls.calibrationNoticeDevice == b)
        #expect(metrics.claimCalibrationNotice(for: b))
        #expect(!metrics.claimCalibrationNotice(for: b))
        metrics.connect(address: addresses[0])
        metrics.recordBatteryObservation(.init(percent: 10, charging: false))
        #expect(metrics.claimCalibrationNotice(for: a))
        metrics.stop()

        let reopened = ListeningMetrics(store: MetricsStore(baseDirectory: root), clock: clock,
                                        audioBackend: FakeCoreAudioBackend())
        defer { reopened.stop() }
        reopened.connect(address: addresses[0])
        reopened.recordBatteryObservation(.init(percent: 80, charging: false))
        #expect(reopened.lastBatteryEvaluation.indicator == .calibrated)
        #expect(!reopened.claimCalibrationNotice(for: a))
        reopened.clearBattery(for: a)
        #expect(reopened.devices.first(where: { $0.id == a })?.calibrationNoticeShown == true)
        #expect(reopened.lastBatteryEvaluation.phase == nil)
    }
}

extension CremaCalibrationTests {
    @Test func noticeWaitsForScrolledHeader() async throws {
        let root = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        let metrics = ListeningMetrics(store: MetricsStore(baseDirectory: root), clock: FakeMetricsClock(),
                                       audioBackend: FakeCoreAudioBackend(),
                                       batteryConfig: .init(calibration: MetricsSampleFixtures.sampleCalibration))
        let controls = SceneController(model: model, sample: true, sampleMetrics: metrics)
        defer { controls.stop() }
        model.connect()
        for _ in 0..<60 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)
        metrics.connect(address: sample.address)
        let id = try #require(metrics.connectedDeviceID)
        metrics.setBatteryEnabled(true, for: id)
        metrics.recordBatteryObservation(.init(percent: 10, charging: false))

        let size = PanelSize()
        size.available = 200
        let panel = CremaWindowController(size: size, loginItem: .offline(), controller: controls)
        let window = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: 398, height: 200),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = panel
        panel.prepareForDisplay()
        panel.view.layoutSubtreeIfNeeded()
        let viewport = try #require(panel.view as? NSScrollView)
        let document = try #require(viewport.documentView)
        let travel = document.bounds.height - viewport.documentVisibleRect.height
        try #require(travel > ConsoleLayout.dome)
        let top = document.isFlipped ? 0 : travel
        document.scroll(NSPoint(x: 0, y: travel - top))
        controls.panel.update(visible: true, key: true, appActive: true)
        #expect(controls.calibrationNoticeDevice == nil)
        document.scroll(NSPoint(x: 0, y: top))
        #expect(controls.calibrationNoticeDevice == id)
        panel.handleWindowClose()
    }

    @Test func failedNoticeSaveKeepsProtectedIndexAndRetriesAfterRecovery() throws {
        let root = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeMetricsClock()
        let address = "00:11:22:33:44:55"
        func open() -> ListeningMetrics {
            let metrics = ListeningMetrics(store: MetricsStore(baseDirectory: root), clock: clock,
                                           audioBackend: FakeCoreAudioBackend(),
                                           batteryConfig: .init(calibration: MetricsSampleFixtures.sampleCalibration))
            metrics.connect(address: address)
            return metrics
        }
        let first = open()
        defer { first.stop() }
        let id = try #require(first.connectedDeviceID)
        first.setBatteryEnabled(true, for: id)
        first.recordBatteryObservation(.init(percent: 10, charging: false))
        let url = root.appendingPathComponent("index.json")
        let original = try Data(contentsOf: url)
        let newer = Data(#"{"schemaVersion":999}"#.utf8)
        try newer.write(to: url, options: .atomic)
        #expect(!first.claimCalibrationNotice(for: id))
        #expect(first.devices.first?.calibrationNoticeShown == nil)
        #expect(first.storageError != nil)
        first.stop()
        #expect(try Data(contentsOf: url) == newer)
        try original.write(to: url, options: .atomic)
        let restored = open()
        defer { restored.stop() }
        restored.recordBatteryObservation(.init(percent: 10, charging: false))
        #expect(restored.claimCalibrationNotice(for: id))
        restored.stop()
        let reopened = open()
        defer { reopened.stop() }
        reopened.recordBatteryObservation(.init(percent: 10, charging: false))
        #expect(reopened.lastBatteryEvaluation.phase == .complete)
        #expect(!reopened.claimCalibrationNotice(for: id))
    }

    @Test func shortForecastDoesNotBlameBatteryVariation() {
        let clock = FakeMetricsClock()
        var data = samples(clock, checks: 5)
        let learner = BatteryLearner(clock: clock, initialFile: data)
        learner.record(.init(percent: 12, charging: false))
        let short = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(short.indicator == .calibrated)
        #expect(short.suppressionReason == .excessiveUncertainty)
        #expect(!short.progressExplanation.contains("varied"))
        data.segments[0].durationSeconds = 3_600
        learner.load(file: data)
        learner.record(.init(percent: 70, charging: false))
        let varied = learner.evaluate(enabled: true, paused: false, connected: true)
        #expect(varied.suppressionReason == .highVariation)
        #expect(varied.progressExplanation.contains("varied"))
    }
}
