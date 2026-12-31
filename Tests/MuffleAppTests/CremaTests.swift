import AppKit
import MuffleLink
import MuffleWire
import SceneKit
import SwiftUI
import Testing
@testable import MuffleApp

@MainActor
@Suite("Universal Crema")
struct CremaTests {
    @Test func appearancePersistsWithoutALaunchSelector() {
        #expect(PanelTheme.selected(nil) == .crema)
        #expect(PanelTheme.selected("unknown") == .crema)
        for theme in PanelTheme.allCases {
            #expect(PanelTheme.selected(theme.rawValue) == theme)
            #expect(theme.appearanceChoices.contains(.bloodMoon) == (theme == .bloodMoon))
        }
        #expect(PanelTheme.crema.appearanceChoices == [.crema, .cremaDark])
        #expect(PanelTheme.crema.switched(optionDown: false) == .cremaDark)
        #expect(PanelTheme.cremaDark.switched(optionDown: false) == .crema)
        #expect(PanelTheme.cremaDark.switched(optionDown: true) == .bloodMoon)
    }

    @Test func demoThemesStayInSync() {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controls = SceneController(model: model, sample: true)
        defer { controls.stop() }
        let panel = CremaPanel(controls: controls, login: .offline(), updates: nil, snapshot: false, close: {})
        let settings = ManageView(controller: controls)
        #expect(settings.themeBinding.wrappedValue == .crema)
        panel.selectTheme(.cremaDark)
        #expect(settings.themeBinding.wrappedValue == .cremaDark)
        settings.themeBinding.wrappedValue = .crema
        #expect(panel.theme == .crema)
        panel.selectTheme(.bloodMoon)
        #expect(settings.themeBinding.wrappedValue == .bloodMoon)
    }

    @Test func batteryWarningsContrastWithTheHeader() {
        func luminance(_ color: Color) -> Float {
            let rgb = color.resolve(in: EnvironmentValues())
            return 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
        }
        for theme in PanelTheme.allCases {
            let palette = theme.palette
            for percent in [0, 15, 16, 30] {
                let battery = Battery(percent: percent, charging: false)
                let tint = palette.domeBatteryColor(battery)
                if palette.isDarkDome {
                    #expect(tint == Color(nsColor: NativeUI.batteryColor(battery)))
                } else {
                    #expect(tint == Color(hex: percent <= 15 ? 0xA31911 : 0x804000))
                }
                // The left-aligned icon sits between the middle and outer gradient stops.
                for background in [palette.domeMid, palette.domeOuter] {
                    let a = luminance(tint), b = luminance(background)
                    #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
                }
            }
            #expect(palette.domeBatteryColor(Battery(percent: 31, charging: false)) == palette.domeInk)
            #expect(palette.domeBatteryColor(Battery(percent: 10, charging: true)) == palette.domeInk)
        }
    }

    @Test func batteryPresentation() async throws {
        for (percent, icon) in [(0, 0), (14, 25), (62, 50), (75, 75), (98, 100)] {
            let battery = Battery(percent: percent, charging: false)
            #expect(NativeUI.batterySymbol(battery) == "battery.\(icon)percent")
        }
        #expect(NativeUI.batteryColor(Battery(percent: 10, charging: false)) == Theme.nsCritical)
        #expect(NativeUI.batteryColor(Battery(percent: 28, charging: false)) == Theme.nsWarning)
        #expect(NativeUI.batterySymbol(Battery(percent: 10, charging: true)) == "battery.100percent.bolt")
        let metrics = ListeningMetrics(sample: true)
        defer { metrics.stop() }
        for variant in ["default", "xm5", "ult"] {
            let sample = SampleHeadset(variant: variant)
            let model = HeadsetModel(opener: { sample })
            let controls = SceneController(model: model, sample: true, sampleMetrics: metrics)
            model.connect()
            for _ in 0..<60 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
            try #require(model.isConnected)
            metrics.connect(address: sample.address)
            let device = try #require(metrics.connectedDeviceID)
            #expect(controls.showsConnectedBattery == (variant == "default"))
            if variant == "default" {
                let forecast = try #require(controls.connectedBattery)
                let estimate = try #require(forecast.label)
                #expect(forecast.rangeHours != nil)
                #expect(forecast.indicator == .calibrated)
                #expect(controls.calibrationNoticeDevice == nil)
                #expect(controls.connectedBattery?.detail?.contains(estimate) == true)
                metrics.setBatteryPaused(true, for: device)
                #expect(metrics.batteryLabel != nil)
                #expect(controls.connectedBattery?.indicator == .paused)
                #expect(controls.connectedBattery?.rangeHours == nil)
                metrics.setBatteryPaused(false, for: device)
            } else {
                #expect(controls.connectedBattery == nil)
            }
            metrics.connect(address: nil)
            #expect(!controls.showsConnectedBattery)
            #expect(controls.connectedBattery == nil)
        }
    }

    @Test func exactReadSetsAndFrames() throws {
        for profile in DeviceProfile.known + [.discovery] {
            let expected = DeviceProfile.identifyReads.union(profile.refreshReads.map(\.body))
            #expect(profile.allowedReads == expected)
            for body in expected { try OpcodeGate.validate(body, for: profile) }
            #expect(throws: WireError.self) { try OpcodeGate.validate([0xF8, 0], for: profile) }
        }
    }

    @Test func inactivePanelPausesBothAnimationsWithoutClosingBatteryDetail() {
        let controls = SceneController(model: HeadsetModel(opener: { throw HeadsetError.noHeadphones }), sample: true)
        defer { controls.stop() }
        let state = controls.panel
        state.presented = true
        state.update(visible: true, key: true, appActive: true)
        #expect(controls.animatePanel)
        state.update(visible: true, key: false, appActive: true)
        #expect(!controls.animatePanel && controls.canShowPanelDetail)
        state.update(visible: true, key: true, appActive: false)
        #expect(!controls.animatePanel)
        state.update(visible: false, key: true, appActive: true)
        #expect(!controls.animatePanel && !controls.canShowPanelDetail)
        state.update(visible: true, key: true, appActive: true)
        controls.setLocked(true)
        #expect(!controls.animatePanel && !controls.canShowPanelDetail)
        controls.setLocked(false)
        #expect(controls.animatePanel)
        state.presented = false
        #expect(!controls.animatePanel && !controls.canShowPanelDetail)
    }

    @Test func hiddenPlaybackPolicy() {
        let view = HeadphoneSCNView(frame: NSRect(x: 0, y: 0, width: 132, height: 92))
        for hardware in SonyHardwareModel.allCases {
            view.configure(hardware: hardware, noiseMode: .cancel, active: true)
            #expect(!view.isPlaying && !view.rendersContinuously)
        }
        #expect(!HeadphoneSCNView.shouldPlay(visible: true, reduced: true, dragging: false))
        #expect(!HeadphoneSCNView.shouldPlay(visible: false, reduced: false, dragging: true))
        #expect(HeadphoneSCNView.shouldPlay(visible: true, reduced: false, dragging: false))
        #expect(!BloodMoonDrips.animates(reduced: true, full: false))
        #expect(!BloodMoonDrips.animates(reduced: false, full: true))
        #expect(BloodMoonDrips.animates(reduced: false, full: false))
    }

    @Test func ambientReleaseRechecksCurrentSession() async throws {
        let sample = SampleHeadset(variant: "ambient")
        let model = HeadsetModel(opener: { sample })
        model.connect()
        for _ in 0..<60 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        let noise = try #require(model.state.noise)
        let controls = SceneController(model: model, sample: true)
        controls.panel.presented = true
        defer { controls.stop() }
        var edit = AmbientEdit(controls: controls, noise: noise)
        edit.value = 20
        #expect(edit.result(model: model, enabled: true)?.ambientLevel == 20)
        #expect(edit.result(model: model, enabled: false) == nil)
        edit.cancelled = true
        #expect(edit.result(model: model, enabled: true) == nil)
        edit.cancelled = false
        controls.setLocked(true)
        controls.setLocked(false)
        #expect(edit.result(model: model, enabled: true) == nil)
        var second = AmbientEdit(controls: controls, noise: noise)
        second.value = 1
        controls.panel.presented = false
        controls.panel.presented = true
        #expect(second.result(model: model, enabled: true) == nil)
        var third = AmbientEdit(controls: controls, noise: noise)
        third.value = 1
        #expect(third.result(model: model, enabled: true)?.ambientLevel == 1)
        sample.onClose?(.disconnected)
        #expect(third.result(model: model, enabled: true) == nil)
    }

    @Test func hiddenPanelReopenAndHeight() async throws {
        let sample = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { sample })
        model.connect()
        for _ in 0..<60 where !model.isConnected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.isConnected)
        let controller = SceneController(model: model, sample: true)
        controller.start()
        defer { controller.stop() }
        let size = PanelSize()
        let panel = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        let window = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: 398, height: 160),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = panel
        panel.prepareForDisplay()
        for _ in 0..<50 where panel.fittedWindowHeight < 300 {
            panel.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!window.isVisible)
        #expect(window.frame.width >= 398)
        #expect(panel.fittedWindowHeight >= 300)
        #expect(window.frame.height == panel.fittedWindowHeight)
        let original = panel.fittedWindowHeight
        model.setNoise(NoiseControl(mode: .ambient, ambientLevel: 12))
        for _ in 0..<50 where panel.fittedWindowHeight <= original {
            panel.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.fittedWindowHeight > original)
        controller.showHistory = true
        for _ in 0..<5 {
            panel.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.fittedWindowHeight > 200)
        controller.showHistory = false
        size.available = 200
        for _ in 0..<50 where panel.fittedWindowHeight != 200 {
            panel.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(panel.fittedWindowHeight == 200)
        var times = [UInt64]()
        for _ in 0..<21 {
            panel.handleWindowClose()
            panel.view.layoutSubtreeIfNeeded()
            let start = DispatchTime.now().uptimeNanoseconds
            panel.prepareForDisplay()
            panel.view.layoutSubtreeIfNeeded()
            times.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        panel.handleWindowClose()
        print("Crema hidden reopen layout ns, first then 20 warm", times)
        #expect(!window.isVisible)
    }

    @Test func sceneKitFallsBackToOpenGLWhenMetalArchitectureIsUnavailable() throws {
        let fallback = HeadphoneSCNView.resolvedOptions(nil, metalSupported: false)
        #expect(fallback?[SCNView.Option.preferredRenderingAPI.rawValue] as? UInt == SCNRenderingAPI.openGLLegacy.rawValue)

        let metalDefault = HeadphoneSCNView.resolvedOptions(nil, metalSupported: true)
        #expect(metalDefault == nil)

        let explicit: [String: Any] = [SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue]
        let preserved = HeadphoneSCNView.resolvedOptions(explicit, metalSupported: false)
        #expect(preserved?[SCNView.Option.preferredRenderingAPI.rawValue] as? UInt == SCNRenderingAPI.metal.rawValue)

        // CoreGraphics terrain fallback renders cleanly without SwiftUI Canvas / MTLLoader.
        let host = NSHostingView(rootView: EqualizerTerrainCanvas(
            gains: [6, 4, 2, 0, -2, -1, 1, 3, 2, 0],
            palette: PanelTheme.crema.palette,
            activeBand: 2,
            hotBand: 0,
            limit: 6,
            useMetal: false
        ))
        host.frame = NSRect(x: 0, y: 0, width: 220, height: 76)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        #expect(rep.pixelsWide >= 220 && rep.pixelsHigh >= 76)
    }
}
