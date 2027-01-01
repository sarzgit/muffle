import AppKit
import MuffleWire
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import MuffleApp
@testable import MuffleLink

@MainActor
@Suite("Stage 4 Blood UI state and redraw isolation")
struct Stage4UIStateAndRedrawTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test("Blood ui_state EQ helpers match Crema clamping, drag endpoints, bitmask, focus, and terrain projection")
    func bloodEQHelpers() throws {
        #expect(BloodUIStateBridge.eqClampBandChecked(10, limit: 6) == 6)
        #expect(BloodUIStateBridge.eqClampBandChecked(-12, limit: 6) == -6)
        #expect(BloodUIStateBridge.eqClampBandChecked(3, limit: 6) == 3)
        #expect(BloodUIStateBridge.eqClampBandChecked(4, limit: 0) == 0)

        let top = try #require(BloodUIStateBridge.eqDragGain(y: 23, height: EqualizerEditor.height, limit: 6))
        #expect(top.snapped == 6)
        #expect(abs(top.continuous - 6.0) < 0.001)

        let bottom = try #require(BloodUIStateBridge.eqDragGain(y: EqualizerEditor.height - 8, height: EqualizerEditor.height, limit: 6))
        #expect(bottom.snapped == -6)
        #expect(abs(bottom.continuous + 6.0) < 0.001)

        let mid = try #require(BloodUIStateBridge.eqDragGain(y: (23 + EqualizerEditor.height - 8) / 2, height: EqualizerEditor.height, limit: 10))
        #expect(mid.snapped == 0)
        #expect(BloodUIStateBridge.eqDragGain(y: .nan, height: EqualizerEditor.height, limit: 6) == nil)
        #expect(BloodUIStateBridge.eqDragGain(y: 30, height: 20, limit: 6) == nil)

        let base = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        #expect(BloodUIStateBridge.eqChangedMaskChecked(previous: base, current: base) == 0)
        #expect(BloodUIStateBridge.eqChangedMaskChecked(previous: base, current: [0, 0, 0, 4, 0, 0, 0, 0, 0, 0]) == (1 << 3))
        #expect(BloodUIStateBridge.eqChangedMaskChecked(previous: [1, 2, 3], current: [1, 5, 3, 7]) == ((1 << 1) | (1 << 3)))

        let tied = BloodUIStateBridge.eqBandFocus(gains: [2, 2, 2, 2, 2], activeBand: nil, hasHotAccent: true)
        #expect(tied.peak == 2)
        #expect(tied.hot == 2)

        let activeOverride = BloodUIStateBridge.eqBandFocus(gains: [2, 5, 2, 1], activeBand: 0, hasHotAccent: true)
        #expect(activeOverride.peak == 1)
        #expect(activeOverride.hot == 0)

        let noHot = BloodUIStateBridge.eqBandFocus(gains: [2, 5, 2, 1], activeBand: 0, hasHotAccent: false)
        #expect(noHot.peak == 1)
        #expect(noHot.hot == nil)

        let proj = try #require(BloodUIStateBridge.eqTerrainProject(
            gains: [6, 0, -6, 3, 0, 0, 0, 0, 0, 0],
            width: 220,
            height: EqualizerEditor.height,
            limit: 6
        ))
        #expect(proj.nodePoint(band: 0).y < proj.nodePoint(band: 1).y)
        #expect(proj.nodePoint(band: 1).y < proj.nodePoint(band: 2).y)
        #expect(proj.gridPoint(depth: 8, sample: 0).y < proj.gridPoint(depth: 0, sample: 0).y)
        #expect(BloodUIStateBridge.eqTerrainProject(gains: [.nan, 0], width: 220, height: 76, limit: 6) == nil)
    }

    @Test("Blood ui_state battery presentation, theme palettes, Blood Moon kinematics, and history chart scaling")
    func bloodPresentationHelpers() throws {
        let charging = Battery(percent: 10, charging: true)
        #expect(BatteryPresentation.symbol(charging) == "battery.100percent.bolt")
        #expect(PanelTheme.crema.palette.domeBatteryColor(charging) == PanelTheme.crema.palette.domeInk)

        #expect(BatteryPresentation.symbol(Battery(percent: 10, charging: false)) == "battery.0percent")
        #expect(BatteryPresentation.symbol(Battery(percent: 25, charging: false)) == "battery.25percent")
        #expect(BatteryPresentation.symbol(Battery(percent: 55, charging: false)) == "battery.50percent")
        #expect(BatteryPresentation.symbol(Battery(percent: 75, charging: false)) == "battery.75percent")
        #expect(BatteryPresentation.symbol(Battery(percent: 95, charging: false)) == "battery.100percent")

        let crema = try #require(BloodUIStateBridge.panelPalette(.crema))
        let cremaDark = try #require(BloodUIStateBridge.panelPalette(.cremaDark))
        let bloodMoon = try #require(BloodUIStateBridge.panelPalette(.bloodMoon))
        #expect(!crema.isDarkDome && crema.hotAccent == nil)
        #expect(cremaDark.isDarkDome && cremaDark.hotAccent == nil)
        #expect(bloodMoon.isDarkDome && bloodMoon.hotAccent != nil)

        let dry = try #require(BloodUIStateBridge.bloodMoonFrame(elapsed: 0, width: 398, height: 320))
        #expect(dry.visible == 0)
        let early = try #require(BloodUIStateBridge.bloodMoonFrame(elapsed: 0.7, width: 398, height: 320))
        #expect(early.visible == 1 && early.settled == 0 && early.has_ledge == 0)
        let mid = try #require(BloodUIStateBridge.bloodMoonFrame(elapsed: 4.0, width: 398, height: 320))
        #expect(mid.visible == 1 && mid.has_ledge == 1)
        let full = try #require(BloodUIStateBridge.bloodMoonFrame(elapsed: 60.0, width: 398, height: 320))
        #expect(full.visible == 1 && full.settled == 1 && full.has_channels == 1)
        #expect(abs(full.channel_level - Double(ConsoleLayout.dome)) < 0.001)

        let layout = try #require(BloodUIStateBridge.historyChartLayout(
            barSeconds: [0, 600, 1200, 300],
            selectedIndex: 1,
            hoveredIndex: 2
        ))
        #expect(!layout.isEmpty)
        #expect(layout.activeIndex == 1)
        #expect(abs(layout.maxSeconds - 1200) < 0.001)
        #expect(abs(layout.heights[1] - 0.5) < 0.001)
        #expect(abs(layout.heights[2] - 1.0) < 0.001)

        let hoverOnly = try #require(BloodUIStateBridge.historyChartLayout(
            barSeconds: [0, 600, 1200],
            selectedIndex: 99,
            hoveredIndex: 2
        ))
        #expect(hoverOnly.activeIndex == 2)

        let emptyLayout = try #require(BloodUIStateBridge.historyChartLayout(
            barSeconds: [0, 0, 0],
            selectedIndex: 0,
            hoveredIndex: 1
        ))
        #expect(emptyLayout.isEmpty)
        #expect(emptyLayout.activeIndex == nil)

        #expect(!BloodMoonDrips.animates(reduced: true, full: false))
        #expect(!BloodMoonDrips.animates(reduced: false, full: true))
        #expect(BloodMoonDrips.animates(reduced: false, full: false))
    }

    @Test("Issue #32: battery ticks notify liveBattery without invalidating EQ, scenes, noise, or panel layout")
    func batteryTickObservationIsolation() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controls = SceneController(model: model, sample: true)
        defer { controls.stop(); model.disconnect() }
        controls.overlay = false
        controls.panel.presented = true
        controls.start()

        model.connect()
        try await settled { model.isConnected }

        let eqInvalidations = Mutex(0)
        let sceneInvalidations = Mutex(0)
        let layoutInvalidations = Mutex(0)
        let noiseInvalidations = Mutex(0)
        let batteryInvalidations = Mutex(0)

        withObservationTracking {
            _ = EqualizerInput(controls)
        } onChange: {
            eqInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = controls.selected
        } onChange: {
            sceneInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = model.liveNoise?.mode
            _ = model.liveEarbuds != nil
            _ = model.liveDSEE != nil
            _ = model.profile.status
        } onChange: {
            layoutInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = model.liveNoise
        } onChange: {
            noiseInvalidations.withLock { $0 += 1 }
        }

        withObservationTracking {
            _ = model.liveBattery
        } onChange: {
            batteryInvalidations.withLock { $0 += 1 }
        }

        var next = headset.state
        let priorPercent = try #require(next.battery?.percent)
        next.battery = Battery(percent: max(1, priorPercent - 1), charging: false)
        headset.state = next
        headset.onStateChange?(next)

        #expect(batteryInvalidations.withLock { $0 } == 1)
        #expect(eqInvalidations.withLock { $0 } == 0)
        #expect(sceneInvalidations.withLock { $0 } == 0)
        #expect(layoutInvalidations.withLock { $0 } == 0)
        #expect(noiseInvalidations.withLock { $0 } == 0)
        #expect(model.liveBattery?.percent == max(1, priorPercent - 1))

        // Now deliver a noise mode change: noise and layout invalidate, while EQ stays untouched.
        var modeNext = headset.state
        modeNext.noise = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 14)
        headset.state = modeNext
        headset.onStateChange?(modeNext)

        #expect(noiseInvalidations.withLock { $0 } == 1)
        #expect(layoutInvalidations.withLock { $0 } == 1)
        #expect(eqInvalidations.withLock { $0 } == 0)
    }

    @Test("Issue #33 & #35: BandControl and SceneStrip Equatable semantics skip unchanged sibling views")
    func equatableBandControlAndSceneStrip() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controls = SceneController(model: model, sample: true)
        defer { controls.stop(); model.disconnect() }
        controls.panel.presented = true
        model.connect()
        try await settled { model.isConnected }

        let source = try #require(EqualizerInput(controls))
        let palette = PanelTheme.crema.palette
        let focus = FocusState<Int?>().projectedValue

        let draggedIndex = 3
        var beforeBands: [BandControl] = []
        var duringDragBands: [BandControl] = []
        for idx in source.setting.bands.indices {
            let baseGain = source.setting.bands[idx]
            beforeBands.append(BandControl(
                index: idx, source: source, label: source.labels[idx],
                gain: baseGain, active: false, hot: false, isFocused: false,
                disabled: false, palette: palette, focusBinding: focus,
                onHover: { _ in }, onDragChanged: { _ in }, onDragEnded: { _ in },
                onDragCancelled: {}, onArrow: { _ in }, onAdjust: { _ in }
            ))
            let isDragged = idx == draggedIndex
            duringDragBands.append(BandControl(
                index: idx, source: source, label: source.labels[idx],
                gain: isDragged ? min(source.limit, baseGain + 2) : baseGain,
                active: isDragged, hot: false, isFocused: false,
                disabled: false, palette: palette, focusBinding: focus,
                onHover: { _ in }, onDragChanged: { _ in }, onDragEnded: { _ in },
                onDragCancelled: {}, onArrow: { _ in }, onAdjust: { _ in }
            ))
        }

        for idx in source.setting.bands.indices {
            if idx == draggedIndex {
                #expect(beforeBands[idx] != duringDragBands[idx])
            } else {
                #expect(beforeBands[idx] == duringDragBands[idx])
            }
        }

        let pinned = controls.library.pinnedScenes
        let stripA = SceneStrip(
            pinned: pinned, selected: nil, disabled: false, palette: palette,
            onApply: { _ in }, onManage: {}
        )
        let stripSame = SceneStrip(
            pinned: pinned, selected: nil, disabled: false, palette: palette,
            onApply: { _ in }, onManage: {}
        )
        let stripSelected = SceneStrip(
            pinned: pinned, selected: pinned.first?.id, disabled: false, palette: palette,
            onApply: { _ in }, onManage: {}
        )
        let stripBloodMoon = SceneStrip(
            pinned: pinned, selected: nil, disabled: false, palette: PanelTheme.bloodMoon.palette,
            onApply: { _ in }, onManage: {}
        )
        #expect(stripA == stripSame)
        #expect(stripA != stripSelected)
        #expect(stripA != stripBloodMoon)
    }
}
