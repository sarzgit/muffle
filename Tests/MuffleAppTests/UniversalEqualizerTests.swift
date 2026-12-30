import SwiftUI
import Testing
import MuffleWire
import MuffleLink
@testable import MuffleApp

@MainActor
private final class EQHeadset: HeadsetControl {
    let profile: DeviceProfile
    var deviceName: String { profile.id }
    var address = "eq-test"
    var state = HeadsetState()
    var onStateChange: ((HeadsetState) -> Void)?
    var onClose: ((HeadsetError) -> Void)?
    var isClosed = false
    var curves: [[Int]] = []
    var picks: [UInt8] = []

    init(_ profile: DeviceProfile, manual: Bool = true) {
        self.profile = profile
        let ten = profile == .wh1000xm6
        let count = ten ? 10 : 6
        let codes: [UInt8] = [0, ten ? 0x30 : 0x16] + (manual ? [0xA0] : [])
        state.equalizerCapability = EqualizerCapability(
            bandCount: count, levelSteps: ten ? 13 : 21, presets: codes.map { EqualizerPreset(code: $0) })
        if ten { state.bandFrequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000] }
        if profile == .ultWear {
            state.equalizer = EqualizerSetting(body: [0x57, 3, 0, 1, 6, 10, 10, 10, 10, 10, 10],
                                               center: 10, layout: .ultSixBand)
        } else {
            state.equalizer = EqualizerSetting(preset: 0, bands: Array(repeating: 0, count: count))
        }
    }

    func refreshLive() async throws {}
    func setNoise(_ target: NoiseControl) async throws {}
    func setDSEE(_ enabled: Bool) async throws {}
    func close() { onClose?(.disconnected) }

    func setManualCurve(_ decibels: [Int]) async throws {
        curves.append(decibels)
        state.equalizer?.preset = Equalizer.manualPreset
        state.equalizer?.bands = decibels
    }

    func selectPreset(_ code: UInt8) async throws {
        picks.append(code)
        state.equalizer?.preset = code
    }
}

@MainActor
@Suite("Crema equalizer")
struct UniversalEqualizerTests {
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        try #require(condition())
    }

    private func connected(_ headset: EQHeadset) async throws -> HeadsetModel {
        let model = HeadsetModel(opener: { headset })
        model.connect()
        try await waitFor { model.isConnected }
        return model
    }

    @Test("The last pending input cannot commit between a lifecycle event and redraw",
          arguments: ["close", "reopen", "lock", "unlock", "history", "listen"])
    func lifetime(_ event: String) async throws {
        let headset = EQHeadset(.wh1000xm6)
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        defer { controls.stop() }
        controls.overlay = false
        controls.panel.presented = true
        let window = CremaWindowController(size: PanelSize(), loginItem: .offline(), controller: controls)
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let source = try #require(EqualizerInput(controls))
        editor.drag(0, y: 23, source: source)
        try #require(editor.preview != nil)
        switch event {
        case "close", "reopen":
            window.handleWindowClose()
            if event == "reopen" { controls.panel.presented = true }
        case "lock", "unlock":
            controls.setLocked(true)
            if event == "unlock" { controls.setLocked(false) }
        case "listen":
            controls.begin(.panel)
            #expect(controls.busy)
        default:
            controls.showHistory = true
            controls.showHistory = false
        }
        // No await, body calculation or simulated SwiftUI onChange here.
        #expect(!editor.suspended)
        editor.release(model)
        editor.arrow(.upArrow, index: 0, source: source, model: model)
        editor.adjust(.increment, index: 0, source: source, model: model)
        editor.select(0x30, source: source, model: model)
        #expect(model.state.equalizer == source.setting)
        #expect(model.presetSelections == 0)
        #expect(headset.curves.isEmpty && headset.picks.isEmpty)
        if event == "listen" { _ = await controls.finishHold() }
    }

    @Test("The two front-edge endpoints map to the full device range with one write per release",
          arguments: [DeviceProfile.wh1000xm6, .wh1000xm5, .wf1000xm5, .ultWear])
    func endpoints(_ profile: DeviceProfile) async throws {
        let headset = EQHeadset(profile)
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let ten = profile == .wh1000xm6
        let limit = ten ? 6 : 10
        let initial = try #require(EqualizerInput(controls))
        let labels = ten ? ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
                         : ["Bass", "400", "1k", "2.5k", "6.3k", "16k"]
        #expect(initial.labels == labels)
        #expect(initial.spokenLabel(0) == (ten ? "31 hertz" : "Clear Bass"))
        #expect(initial.spokenLabel(3) == (ten ? "250 hertz" : "2.5 kilohertz"))
        #expect(initial.presets.map(\.code) == (ten ? [0, 0x30, 0xA0] : [0, 0x16, 0xA0]))

        editor.drag(0, y: 45.5, source: initial)
        #expect(editor.preview?.gain == 0)
        editor.drag(0, y: 44, source: initial)
        let fractional = try #require(editor.preview?.gain)
        #expect(fractional > 0 && fractional < 1)
        editor.drag(0, y: 23, source: initial)
        #expect(editor.preview?.gain == CGFloat(limit))
        #expect(model.state.equalizer == initial.setting)
        #expect(headset.curves.isEmpty)
        editor.release(model)
        editor.release(model)
        try await waitFor { headset.curves.count == 1 }
        var expected = Array(repeating: 0, count: ten ? 10 : 6)
        expected[0] = limit
        #expect(headset.curves == [expected])

        let next = try #require(EqualizerInput(controls))
        editor.drag(expected.count - 1, y: 68, source: next)
        #expect(editor.preview?.gain == CGFloat(-limit))
        editor.release(model)
        try await waitFor { headset.curves.count == 2 }
        expected[expected.count - 1] = -limit
        #expect(headset.curves.last == expected)
        #expect(model.state.equalizer?.preset == Equalizer.manualPreset)
    }

    @Test("Arrow keys and VoiceOver share gain bounds and preserve other bands")
    func adjustments() async throws {
        let headset = EQHeadset(.wh1000xm5)
        headset.state.equalizer?.bands = [9, -9, 2, 3, 4, 5]
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let start = try #require(EqualizerInput(controls))
        editor.arrow(.upArrow, index: 0, source: start, model: model)
        try await waitFor { headset.curves.count == 1 }
        let upper = try #require(EqualizerInput(controls))
        editor.arrow(.upArrow, index: 0, source: upper, model: model)
        editor.adjust(.decrement, index: 1, source: upper, model: model)
        try await waitFor { headset.curves.count == 2 }
        let lower = try #require(EqualizerInput(controls))
        editor.adjust(.decrement, index: 1, source: lower, model: model)
        editor.arrow(.downArrow, index: 0, source: lower, model: model)
        try await waitFor { headset.curves.count == 3 }
        let latest = try #require(EqualizerInput(controls))
        editor.adjust(.increment, index: 1, source: latest, model: model)
        try await waitFor { headset.curves.count == 4 }
        #expect(headset.curves == [
            [10, -9, 2, 3, 4, 5], [10, -10, 2, 3, 4, 5],
            [9, -10, 2, 3, 4, 5], [9, -9, 2, 3, 4, 5]
        ])
    }

    @Test("ULT without Manual keeps advertised presets but refuses all curve inputs")
    func ultPresets() async throws {
        let headset = EQHeadset(.ultWear, manual: false)
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let source = try #require(EqualizerInput(controls))
        #expect(source.hasGraph && !source.editable)
        editor.drag(0, y: 23, source: source)
        #expect(editor.preview == nil)
        editor.release(model)
        editor.arrow(.upArrow, index: 0, source: source, model: model)
        editor.adjust(.decrement, index: 2, source: source, model: model)
        editor.select(0xA0, source: source, model: model)
        editor.select(0x30, source: source, model: model)
        #expect(model.state.equalizer == source.setting)
        #expect(model.presetSelections == 0)
        editor.select(0x16, source: source, model: model)
        try await waitFor { headset.picks == [0x16] }
        #expect(headset.curves.isEmpty)
        headset.state.equalizerCapability = nil
        headset.onStateChange?(headset.state)
        #expect(EqualizerInput(controls) == nil)
    }

    @Test("Removing ULT Manual invalidates the pending release before the panel redraws")
    func lostManual() async throws {
        let headset = EQHeadset(.ultWear)
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let source = try #require(EqualizerInput(controls))
        editor.drag(0, y: 68, source: source)
        try #require(editor.preview != nil)
        headset.state.equalizerCapability?.presets.removeAll { $0.code == Equalizer.manualPreset }
        headset.onStateChange?(headset.state)
        editor.release(model)
        editor.select(Equalizer.manualPreset, source: source, model: model)
        #expect(model.state.equalizer == source.setting)
        #expect(model.presetSelections == 0)
        #expect(headset.curves.isEmpty)
    }

    @Test("A stale release cannot overwrite a new report, preset selection or connection",
          arguments: ["preset", "reselect", "curve", "labels", "bands", "revision", "device", "suspend", "cancel"])
    func staleGesture(_ event: String) async throws {
        let headset = EQHeadset(.wh1000xm6)
        let model = try await connected(headset)
        defer { model.disconnect() }
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var editor = EqualizerEditor()
        editor.setSuspended(false)
        let source = try #require(EqualizerInput(controls))
        editor.drag(0, y: 23, source: source)
        try #require(editor.preview != nil)
        switch event {
        case "preset": headset.state.equalizer?.preset = 0x30
        case "reselect": model.selectPreset(source.setting.preset)
        case "curve": headset.state.equalizer?.bands[1] = 2
        case "labels": headset.state.bandFrequencies?.removeLast()
        case "bands": headset.state.equalizer?.bands.removeLast()
        case "revision", "device":
            model.disconnect()
            if event == "device" { headset.address = "other" }
            model.connect()
            try await waitFor { model.isConnected }
        case "suspend":
            editor.setSuspended(true)
            editor.setSuspended(false)
        default: editor.cancel()
        }
        headset.onStateChange?(headset.state)
        let current = try #require(EqualizerInput(controls))
        if event == "labels" || event == "bands" { #expect(!current.hasGraph) }
        if event == "suspend" || event == "cancel" {
            editor.drag(0, y: 68, source: current)
            #expect(editor.preview == nil)
        }
        editor.release(model)
        #expect(model.state.equalizer == current.setting)
        #expect(editor.preview == nil)
        #expect(headset.curves.isEmpty)
    }
}
