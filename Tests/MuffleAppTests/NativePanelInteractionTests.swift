import AppKit
import MuffleWire
import Testing
@testable import MuffleApp
@testable import MuffleLink

@MainActor
private extension NSView {
    var descendants: [NSView] { subviews.flatMap { [$0] + $0.descendants } }

    func button(_ name: String) throws -> NSView {
        try #require(descendants.first { $0.accessibilityRole() == .button && $0.accessibilityLabel() == name })
    }
}

@MainActor
@Suite("Native panel editing and history")
struct NativePanelInteractionTests {
    private func makePanel(_ controller: SceneController) -> NativePanelViewController {
        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let panel = NativePanelViewController(size: size, model: controller.model, loginItem: .offline(), controller: controller)
        _ = panel.view
        panel.prepareForDisplay()
        return panel
    }

    @Test("ULT WEAR shows the connected panel and accepts Ambient and Clear Bass edits")
    func ultWearPanel() async throws {
        let headset = SampleHeadset(variant: "ult")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        model.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.isConnected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.profile == .ultWear)
        let panel = makePanel(controller)
        #expect(!controller.supported) // Scenes and Quick Listen are XM6-only.
        #expect(!panel.view.descendants.contains {
            $0.accessibilityLabel() == "Untested model, report support" && !$0.isHiddenOrHasHiddenAncestor
        })
        let ambient = try panel.view.button("Ambient sound")
        try #require(ambient.accessibilityPerformPress())
        let graph = try #require(panel.view.descendants.compactMap { $0 as? NativeEqualizerGraphView }.first)
        let sliders = graph.subviews.filter { $0.accessibilityRole() == .slider }
        try #require(sliders.count == 6)
        try #require(sliders[0].accessibilityPerformDecrement())
        let settled = ContinuousClock.now + .seconds(2)
        while headset.state.equalizer?.bands.first != 6, ContinuousClock.now < settled {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(headset.state.noise?.mode == .ambient)
        #expect(headset.state.equalizer?.bands == [6, 2, -2, 1, 3, 5])
        #expect(headset.state.dsee == nil)
    }

    @Test("Hidden edits cannot reach the headset and cancelled Ambient changes are rolled back")
    func cancelEdits() async throws {
        // Independent panels can observe the full 400 ms and 500 ms debounce windows together.
        async let history: Void = checkCancelledEdits(history: true)
        async let close: Void = checkCancelledEdits(history: false)
        _ = try await (history, close)
    }

    private func checkCancelledEdits(history: Bool) async throws {
        let headset = SampleHeadset(variant: "ambient")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        model.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.isConnected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.isConnected)
        let panel = makePanel(controller)
        let slider = try #require(panel.view.descendants.compactMap { $0 as? NativeAmbientSlider }.first)
        let graph = try #require(panel.view.descendants.compactMap { $0 as? NativeEqualizerGraphView }.first)
        let initialBands = headset.state.equalizer?.bands
        let original = try #require(headset.state.noise?.ambientLevel)
        try #require(slider.accessibilityPerformIncrement())
        #expect(slider.accessibilityValue() as? String == String(original + 1))
        graph.nudgeBand(0, by: -1)
        if history {
            controller.showHistory = true
            let hiddenDeadline = ContinuousClock.now + .seconds(2)
            while !graph.isHiddenOrHasHiddenAncestor, ContinuousClock.now < hiddenDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(graph.isHiddenOrHasHiddenAncestor)
            let spaceKey = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: " ",
                charactersIgnoringModifiers: " ",
                isARepeat: false,
                keyCode: 49
            ))
            #expect(!slider.acceptsFirstResponder)
            #expect(!slider.accessibilityPerformIncrement())
            let hiddenBoxes = panel.view.descendants.compactMap { $0 as? ActionBoxView }.filter { $0.isHiddenOrHasHiddenAncestor && $0.isEnabled }
            try #require(!hiddenBoxes.isEmpty)
            for box in hiddenBoxes {
                #expect(!box.acceptsFirstResponder)
                #expect(!box.accessibilityPerformPress())
                box.keyDown(with: spaceKey)
            }
            let quickListen = try #require(panel.view.descendants.first { $0.accessibilityLabel() == "Quick Listen" })
            try #require(quickListen.isHiddenOrHasHiddenAncestor)
            #expect(!quickListen.acceptsFirstResponder)
            #expect(!quickListen.accessibilityPerformPress())
            quickListen.keyDown(with: spaceKey)
        } else {
            panel.handleWindowClose()
            panel.prepareForDisplay()
        }
        try await Task.sleep(for: .milliseconds(600))
        let action: Comment = history ? "Opening History" : "Closing the panel"
        #expect(headset.state.noise?.mode == .ambient, action)
        #expect(headset.state.noise?.ambientLevel == original, action)
        #expect(headset.state.equalizer?.bands == initialBands, action)
        #expect(slider.accessibilityValue() as? String == String(original), action)
        #expect(controller.quickSource == nil, action)
    }

    @Test("An invalid EQ update cancels keyboard edits even after the graph returns")
    func invalidEQ() async throws {
        async let bands: Void = checkEQ(invalid: .bands)
        async let labels: Void = checkEQ(invalid: .labels)
        async let missing: Void = checkEQ(invalid: .setting)
        async let valid: Void = checkEQ(invalid: nil)
        _ = try await (bands, labels, missing, valid)
    }

    private enum InvalidEQ { case bands, labels, setting }

    private func checkEQ(invalid: InvalidEQ?) async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        model.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.isConnected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.isConnected)
        let panel = makePanel(controller)
        let graph = try #require(panel.view.descendants.compactMap { $0 as? NativeEqualizerGraphView }.first)
        let band = try #require(graph.subviews.first { $0.accessibilityRole() == .slider })
        let initial = try #require(headset.state.equalizer)
        try #require(band.accessibilityPerformDecrement())
        if let invalid {
            var changed = headset.state
            switch invalid {
            case .bands: changed.equalizer?.bands.removeLast()
            case .labels: changed.bandFrequencies?.removeLast()
            case .setting: changed.equalizer = nil
            }
            headset.onStateChange?(changed)
            _ = panel.layoutForSnapshot()
            try #require(graph.isHiddenOrHasHiddenAncestor)
            #expect(!graph.acceptsFirstResponder)
            #expect(!band.accessibilityPerformDecrement())
            let downArrow = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 125
            ))
            graph.keyDown(with: downArrow)
            headset.onStateChange?(headset.state)
            _ = panel.layoutForSnapshot()
            try #require(!graph.isHiddenOrHasHiddenAncestor)
        }
        if invalid != nil {
            try await Task.sleep(for: .milliseconds(600))
            #expect(headset.state.equalizer == initial)
        } else {
            var expected = initial.bands
            expected[0] -= 1
            let commitDeadline = ContinuousClock.now + .seconds(2)
            while headset.state.equalizer?.bands != expected, ContinuousClock.now < commitDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(headset.state.equalizer?.bands == expected)
        }
    }

    @Test func accessibleSliders() throws {
        let slider = NativeAmbientSlider()
        slider.setValue(10)
        #expect(slider.accessibilityValue() as? String == "10")
        slider.isEnabled = false
        #expect(!slider.isAccessibilityEnabled())
        #expect(!slider.accessibilityPerformIncrement())

        let graph = NativeEqualizerGraphView()
        graph.update(bands: [0], preset: 0, presetSelections: 0, labels: ["31"], range: 6, controlRevision: 0)
        let band = try #require(graph.subviews.first { $0.accessibilityRole() == .slider })
        graph.isEnabled = false
        #expect(!band.accessibilityPerformIncrement())
        #expect(!band.accessibilityPerformDecrement())
    }

    @Test("A reused Scene tile reflows as other pinned Scenes are added")
    func sceneTileWidth() async throws {
        let model = HeadsetModel(opener: { SampleHeadset(variant: "default") })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        model.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.isConnected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.isConnected)
        var scenes = controller.library.scenes
        scenes[0].name = "Deep focus project"
        try #require(controller.save([scenes[0]]))
        let panel = makePanel(controller)
        let label = try #require(panel.view.descendants.compactMap { $0 as? NSTextField }.first {
            $0.stringValue == scenes[0].name
        })
        let wide = label.frame
        try #require(controller.save(scenes))
        _ = panel.layoutForSnapshot()
        #expect(label.frame.width < wide.width)
        #expect(label.frame.height > wide.height)
    }

    @Test("Opening History releases a panel Quick Listen hold")
    func historyReleasesPanelHold() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        controller.overlay = false
        defer { controller.stop() }
        model.connect()
        let deadline = ContinuousClock.now + .seconds(3)
        while !model.isConnected, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.isConnected)
        let panel = makePanel(controller)
        controller.begin(.panel)
        while !model.quickListening, ContinuousClock.now < deadline { await Task.yield() }
        try #require(model.quickListening)
        try #require(model.state.noise?.mode == .ambient)
        try #require(model.state.noise?.ambientLevel == 20)
        try #require(controller.quickSource == .panel)
        let history = try #require(panel.view.descendants.first {
            $0.accessibilityLabel()?.hasPrefix("History") == true && $0.accessibilityRole() == .button
        })
        try #require(history.accessibilityPerformPress())
        while controller.quickSource != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.showHistory)
        #expect(controller.quickSource == nil)
        #expect(model.state.noise?.mode == .noiseCancelling)
    }

    @Test("A press in the gap below the EQ cannot start a drag")
    func eqGraphBounds() async throws {
        let graph = NativeEqualizerGraphView(frame: NSRect(x: 0, y: 0, width: 240, height: 110))
        let window = NSWindow(contentRect: graph.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = graph
        defer { window.close() }
        graph.update(bands: [0, 0], preset: 0xA0, presetSelections: 0, labels: ["31", "63"], range: 6, controlRevision: 0)
        var writes: [[Int]] = []
        graph.onCommit = { writes.append($0) }
        func input(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: graph.convert(NSPoint(x: 40, y: y), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        graph.mouseDown(with: try input(.leftMouseDown, 95))
        graph.mouseDragged(with: try input(.leftMouseDragged, 0))
        graph.mouseUp(with: try input(.leftMouseUp, 0))
        await settleMainActor()
        #expect(writes.isEmpty)
        graph.mouseDown(with: try input(.leftMouseDown, 35))
        graph.mouseDragged(with: try input(.leftMouseDragged, 100))
        graph.mouseUp(with: try input(.leftMouseUp, 100))
        await settleMainActor()
        #expect(writes == [[-6, 0]])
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

    @Test("Switching between empty and full periods keeps History, footer and window aligned")
    func periodLayout() throws {
        let clock = FakeMetricsClock()
        let controller = try historyController(clock: clock)
        defer { controller.stop() }
        clock.advanceBoth(seconds: 86_400)
        try #require(controller.metrics.historySummary(for: .day).isEmpty)
        try #require(!controller.metrics.historySummary(for: .week).isEmpty)
        let panel = makePanel(controller)
        let history = try #require(panel.view.descendants.compactMap { $0 as? NativeHistoryPanelView }.first)
        let window = PanelWindow(contentRect: panel.view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = panel
        defer { window.close() }
        let manage = try panel.view.button("Manage")
        let initialHeight = panel.fittedWindowHeight
        let initialFrame = history.frame
        let footerY = manage.convert(manage.bounds, to: panel.view).minY
        try #require(try panel.view.button("Day history").accessibilityPerformPress())
        #expect(history.frame.origin == NSPoint(x: Theme.gutter, y: Theme.gutter))
        #expect(window.frame.height == panel.fittedWindowHeight)
        #expect(manage.convert(manage.bounds, to: history.superview).minY > history.frame.maxY)
        #expect(panel.fittedWindowHeight < initialHeight)
        #expect(manage.convert(manage.bounds, to: panel.view).minY < footerY)
        try #require(try panel.view.button("Week history").accessibilityPerformPress())
        #expect(history.frame == initialFrame)
        #expect(window.frame.height == initialHeight)
        #expect(manage.convert(manage.bounds, to: history.superview).minY > history.frame.maxY)
        #expect(panel.fittedWindowHeight == initialHeight)
        #expect(manage.convert(manage.bounds, to: panel.view).minY == footerY)
    }

    @Test("VoiceOver can inspect and select each History bar", arguments: HistoryPeriod.allCases)
    func barAccessibility(period: HistoryPeriod) throws {
        let controller = try historyController(clock: FakeMetricsClock())
        defer { controller.stop() }
        let panel = makePanel(controller)
        let control = try panel.view.button(period.rawValue + " history")
        try #require(control.accessibilityPerformPress())
        let summary = controller.metrics.historySummary(for: period)
        try #require(!summary.isEmpty)
        for bar in summary.bars {
            let button = try panel.view.button(bar.detailLabel)
            #expect(button.accessibilityValue() as? String == MetricsDurationFormatter.spokenDuration(seconds: bar.seconds))
            #expect(!button.isAccessibilitySelected())
            #expect(button.accessibilityPerformPress())
            #expect(button.isAccessibilitySelected())
            #expect(button.accessibilityPerformPress())
            #expect(!button.isAccessibilitySelected())
        }
    }

    @Test("Reopening paused History after midnight refreshes the selected day without a battery update")
    func historyMidnight() throws {
        let clock = FakeMetricsClock()
        let controller = try historyController(clock: clock)
        defer { controller.stop() }
        let panel = makePanel(controller)
        let day = try panel.view.button("Day history")
        try #require(day.accessibilityPerformPress())
        let chart = try #require(panel.view.descendants.first {
            $0.accessibilityLabel()?.hasPrefix("Estimated listening history chart") == true
        })
        try #require(!chart.isHidden)
        let bar = try chart.button("08:00-12:00")
        try #require(bar.accessibilityPerformPress())
        try #require(bar.isAccessibilitySelected())
        panel.handleWindowClose()
        clock.advanceBoth(seconds: 86_400)
        panel.prepareForDisplay()
        controller.metrics.refreshDisplayState()
        let summary = controller.metrics.historySummary(for: .day)
        try #require(summary.isEmpty)
        #expect(chart.isHidden)
        #expect(!bar.isAccessibilitySelected())
        let readout = panel.view.descendants.compactMap { $0 as? NSTextField }
            .filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        #expect(readout.contains(summary.rangeLabel.uppercased()))
        #expect(readout.contains("No history"))
        #expect(!readout.contains("Total No history"))
        #expect(chart.accessibilityLabel()?.contains(summary.rangeLabel) == true)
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
        let history = NativeHistoryPanelView(metrics: metrics, onBack: {})
        history.syncAndLayout(width: 296)
        let menu = try #require(history.descendants.compactMap { $0 as? NSPopUpButton }.first)
        try #require(menu.numberOfItems == records.count)
        let titles = menu.itemTitles
        #expect(Set(titles).count == records.count)
        #expect(titles[0] == aliases[0])
        if existingSuffix { #expect(titles[2] == aliases[2]) }
        for index in records.indices.reversed() {
            menu.selectItem(at: index)
            try #require(menu.sendAction(menu.action, to: menu.target))
            #expect(metrics.selectedDeviceID == records[index].id)
            history.syncAndLayout(width: 296)
            #expect(menu.indexOfSelectedItem == index)
            #expect(menu.itemTitles == titles)
            #expect(menu.accessibilityLabel() == "Headset, \(titles[index])")
        }
        #expect(metrics.devices.map(\.alias) == aliases)
    }

    @Test("A different screen height is applied synchronously before showing the window")
    func immediateResize() {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        let panel = makePanel(controller)
        let full = panel.fittedWindowHeight
        panel.handleWindowClose()
        panel.size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 164)
        panel.prepareForDisplay()
        #expect(panel.fittedWindowHeight == 140)
        panel.handleWindowClose()
        panel.size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        panel.prepareForDisplay()
        #expect(panel.fittedWindowHeight == full)
    }
}
