import AppKit
import MuffleWire
import SwiftUI
import Testing
@testable import MuffleApp
@testable import MuffleLink

@MainActor
@Suite("Crema panel editing and history")
struct CremaPanelInteractionTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    private func makePanel(_ controller: SceneController) -> CremaWindowController {
        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let panel = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        _ = panel.view
        panel.prepareForDisplay()
        return panel
    }

    @Test("ULT WEAR connects with 6-band Clear Bass EQ and accepts Ambient and curve edits")
    func ultWearPanel() async throws {
        let headset = SampleHeadset(variant: "ult")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        model.connect()
        try await settled { model.isConnected }
        try #require(model.profile == .ultWear)
        let panel = makePanel(controller)
        _ = panel
        #expect(!controller.supported) // Scenes and Quick Listen are XM6-only.
        #expect(model.profile.status == .verified)
        #expect(headset.state.dsee == nil)

        var target = try #require(model.state.noise)
        target.mode = .ambient
        model.setNoise(target)
        let input = try #require(EqualizerInput(controller))
        #expect(input.layout == .ultSixBand)
        #expect(input.labels.count == 6)
        #expect(input.spokenLabel(0) == "Clear Bass")
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        editor.adjust(.decrement, index: 0, source: input, model: model)
        try await settled { headset.state.equalizer?.bands.first == 6 }
        #expect(headset.state.noise?.mode == .ambient)
        #expect(headset.state.equalizer?.bands == [6, 2, -2, 1, 3, 5])
    }

    @Test("Opening History or closing the panel blocks pending Ambient and EQ edits")
    func cancelEdits() async throws {
        for openHistory in [true, false] {
            let headset = SampleHeadset(variant: "ambient")
            let model = HeadsetModel(opener: { headset })
            let controller = SceneController(model: model, sample: true)
            defer { controller.stop() }
            model.connect()
            try await settled { model.isConnected }
            let panel = makePanel(controller)

            let noise = try #require(model.state.noise)
            let initialBands = headset.state.equalizer?.bands
            let original = noise.ambientLevel
            var ambientEdit = AmbientEdit(controls: controller, noise: noise)
            ambientEdit.value = Double(min(20, original + 1))

            let eqSource = try #require(EqualizerInput(controller))
            var eqEditor = EqualizerEditor()
            eqEditor.setSuspended(false)
            eqEditor.drag(0, y: 60, source: eqSource)

            if openHistory {
                controller.showHistory = true
            } else {
                panel.handleWindowClose()
                panel.prepareForDisplay()
            }

            #expect(ambientEdit.result(model: model, enabled: controller.canEditPanel) == nil)
            eqEditor.release(model)
            await settleMainActor()
            #expect(headset.state.noise?.mode == .ambient)
            #expect(headset.state.noise?.ambientLevel == original)
            #expect(headset.state.equalizer?.bands == initialBands)
            #expect(controller.quickSource == nil)
        }
    }

    @Test("An invalid EQ update disables graph edits until valid data returns")
    func invalidEQ() async throws {
        enum InvalidEQ { case bands, labels, setting }
        for invalid in [InvalidEQ.bands, .labels, .setting] {
            let headset = SampleHeadset(variant: "default")
            let model = HeadsetModel(opener: { headset })
            let controller = SceneController(model: model, sample: true)
            defer { controller.stop() }
            model.connect()
            try await settled { model.isConnected }
            _ = makePanel(controller)

            let initial = try #require(headset.state.equalizer)
            let before = try #require(EqualizerInput(controller))
            var editor = EqualizerEditor()
            editor.setSuspended(false)
            editor.drag(0, y: 60, source: before)

            var changed = headset.state
            switch invalid {
            case .bands: changed.equalizer?.bands.removeLast()
            case .labels: changed.bandFrequencies?.removeLast()
            case .setting: changed.equalizer = nil
            }
            headset.onStateChange?(changed)

            if invalid == .setting {
                #expect(EqualizerInput(controller) == nil)
            } else {
                let degraded = try #require(EqualizerInput(controller))
                #expect(!degraded.hasGraph)
                #expect(!degraded.editable)
            }
            editor.release(model)
            await settleMainActor()
            #expect(headset.state.equalizer == initial)
        }
    }

    @Test("Closing the panel releases an active panel Quick Listen hold")
    func closeReleasesPanelHold() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        controller.overlay = false
        defer { controller.stop() }
        model.connect()
        try await settled { model.isConnected }
        let panel = makePanel(controller)

        controller.begin(.panel)
        try await settled { model.quickListening && controller.quickSource == .panel }
        try #require(model.state.noise?.mode == .ambient)
        try #require(model.state.noise?.ambientLevel == 20)

        panel.handleWindowClose()
        try await settled { controller.quickSource == nil }
        #expect(model.state.noise?.mode == .noiseCancelling)
    }

    private func historyController(clock: FakeMetricsClock) throws -> SceneController {
        let metrics = ListeningMetrics(sample: true, store: nil, clock: clock, audioBackend: FakeCoreAudioBackend())
        let device = try #require(metrics.activeDevice)
        metrics.setBatteryEnabled(false, for: device.id)
        metrics.setHistoryPaused(true, for: device.id)
        let controller = SceneController(model: HeadsetModel(opener: { throw HeadsetError.noHeadphones }),
                                         sample: true, sampleMetrics: metrics)
        controller.showHistory = true
        return controller
    }

    @Test("History bars expose spoken durations and detail labels across Day, Week, and Month",
          arguments: HistoryPeriod.allCases)
    func barAccessibilityPresentation(period: HistoryPeriod) throws {
        let controller = try historyController(clock: FakeMetricsClock())
        defer { controller.stop() }
        let summary = controller.metrics.historySummary(for: period)
        try #require(!summary.isEmpty)
        for (index, bar) in summary.bars.enumerated() {
            let inspected = HistoryViewPresentation.make(
                metrics: controller.metrics,
                period: period,
                selectedBarIndex: index,
                hoveredBarIndex: nil
            )
            #expect(inspected.presentation.caption == bar.detailLabel.uppercased())
            #expect(inspected.presentation.totalRight == "Total \(summary.formattedTotal)")
            #expect(!MetricsDurationFormatter.spokenDuration(seconds: bar.seconds).isEmpty)
            #expect(inspected.presentation.chartAccessibilityLabel.contains(summary.rangeLabel))
        }
    }

    @Test("Reopening paused History after midnight clears selected bars and refreshes the empty day")
    func historyMidnight() throws {
        let clock = FakeMetricsClock()
        let controller = try historyController(clock: clock)
        defer { controller.stop() }

        let before = HistoryViewPresentation.make(
            metrics: controller.metrics, period: .day, selectedBarIndex: 2, hoveredBarIndex: nil
        )
        try #require(!before.summary.isEmpty)
        #expect(before.presentation.totalRight != nil)

        clock.advanceBoth(seconds: 86_400)
        controller.metrics.refreshDisplayState()
        let after = HistoryViewPresentation.make(
            metrics: controller.metrics, period: .day, selectedBarIndex: 2, hoveredBarIndex: nil
        )
        #expect(after.summary.isEmpty)
        #expect(after.presentation.caption == after.summary.rangeLabel.uppercased())
        #expect(after.presentation.primaryText == "No history")
        #expect(after.presentation.totalRight == nil)
        #expect(after.presentation.chartAccessibilityLabel.contains(after.summary.rangeLabel))
    }

    @Test("History preserves separate selections for identical saved headset names",
          arguments: [false, true])
    func sameNameDevices(existingSuffix: Bool) throws {
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MetricsStore(baseDirectory: dir)
        let clock = FakeMetricsClock()
        var aliases = ["WH-1000XM6", "WH-1000XM6"]
        if existingSuffix { aliases.append("WH-1000XM6 (2)") }
        let records = try aliases.enumerated().map { index, alias in
            MetricsDeviceRecord(id: try store.deviceID(forRawAddress: "headset-\(index)"), alias: alias,
                historyEnabled: true, historyPaused: false, batteryEnabled: false, batteryPaused: false,
                createdAt: clock.now, lastSeenAt: clock.now)
        }
        try store.saveIndex(MetricsIndexFile(devices: records))
        let metrics = ListeningMetrics(store: store, clock: clock, audioBackend: FakeCoreAudioBackend())
        defer { metrics.stop() }

        let disambiguated = HistoryViewPresentation.disambiguatedDevices(metrics.devices)
        try #require(disambiguated.count == records.count)
        let titles = disambiguated.map(\.title)
        #expect(Set(titles).count == records.count)
        #expect(titles[0] == aliases[0])
        if existingSuffix {
            #expect(titles[1] == "WH-1000XM6 (3)")
            #expect(titles[2] == aliases[2])
        } else {
            #expect(titles[1] == "WH-1000XM6 (2)")
        }
        for index in records.indices.reversed() {
            metrics.selectedDeviceID = records[index].id
            let state = HistoryViewPresentation.make(
                metrics: metrics, period: .week, selectedBarIndex: nil, hoveredBarIndex: nil
            )
            #expect(metrics.selectedDeviceID == records[index].id)
            #expect(state.presentation.selectedDeviceTitle == titles[index])
            #expect(state.presentation.devices.map(\.title) == titles)
        }
        #expect(metrics.devices.map(\.alias) == aliases)
    }

    @Test("A different screen height updates CremaWindowController synchronously on reopen")
    func immediateResize() async throws {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let panel = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        _ = panel.view
        panel.prepareForDisplay()
        try await settled { panel.fittedWindowHeight >= 150 }
        let full = panel.fittedWindowHeight

        panel.handleWindowClose()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 164)
        panel.prepareForDisplay()
        #expect(panel.fittedWindowHeight == 120)

        panel.handleWindowClose()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        panel.prepareForDisplay()
        #expect(panel.fittedWindowHeight == full)
    }
}
