import SwiftUI
import SceneKit
import MuffleLink
import MuffleWire

extension SceneController {
    /// The metrics store can still have a selected, previously connected headset.
    var showsConnectedBattery: Bool { supported && metrics.connectedDeviceID != nil }
    var connectedBattery: BatteryForecastEvaluation? {
        showsConnectedBattery ? metrics.lastBatteryEvaluation : nil
    }

    var calibrationNoticeDevice: String? {
        guard !metrics.isSampleMode, canShowPanelDetail, panel.focused, panel.headerVisible,
              model.state.battery != nil,
              connectedBattery?.phase == .complete else { return nil }
        return metrics.connectedDeviceID
    }
}

extension PanelPalette {
    @MainActor
    func domeBatteryColor(_ battery: Battery) -> Color {
        guard !battery.charging, battery.percent <= 30 else { return domeInk }
        if isDarkDome { return Color(nsColor: NativeUI.batteryColor(battery)) }
        return battery.percent <= 15 ? Color(hex: 0xA31911) : Color(hex: 0x804000)
    }
}

struct CremaHeader: View {
    let model: HeadsetModel
    let controls: SceneController
    let snapshot: Bool
    let close: () -> Void
    let toggle: () -> Void
    @State private var showingDetail = false
    @State private var noticeFor: String?
    @Environment(\.panelTheme) private var theme

    private var p: PanelPalette { theme.palette }

    var body: some View {
        let noticeDevice = controls.calibrationNoticeDevice
        ZStack {
            RadialGradient(colors: [p.domeInner, p.domeMid, p.domeOuter],
                           center: UnitPoint(x: 0.58, y: 0.46), startRadius: 8, endRadius: 210)
            DomeDragArea().accessibilityHidden(true)
            if model.isConnected {
                if theme == .bloodMoon {
                    Circle().fill(p.domeFill.opacity(0.65)).frame(width: 86).offset(x: 18)
                }
                let hardware = SonyHardwareModel(modelName: model.profile.id)
                let mode = model.state.noise.map { XM6Mode($0.mode) }
                Group {
                    if snapshot {
                        StaticHeadphones(hardware: hardware, mode: mode, red: theme == .bloodMoon)
                    } else {
                        Headphone3DView(hardware: hardware, noiseMode: mode, active: controls.animatePanel, bloodMoon: theme == .bloodMoon)
                            .equatable()
                    }
                }
                .frame(width: 132, height: 92).offset(x: 18)
                .accessibilityHidden(true)
                .help("Drag to rotate. Shift-drag to roll. Double-click to reset.")
            }
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    if model.isConnected {
                        Text([model.state.codec?.name, model.state.firmware].compactMap { $0 }.joined(separator: " · "))
                            .consoleFont(9, weight: .semibold, design: .monospaced)
                            .lineLimit(1).foregroundStyle(p.domeMuted)
                        Text(model.profile.id).consoleFont(13.5, weight: .bold).minimumScaleFactor(0.7).lineLimit(1)
                        if model.profile.status == .untested {
                            Text("Untested").consoleFont(10, weight: .semibold)
                        }
                        if let battery = model.state.battery {
                            let evaluation = controls.connectedBattery
                            let detail = evaluation?.detail ?? evaluation?.progressTitle
                            Button { showingDetail.toggle() } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: NativeUI.batterySymbol(battery))
                                        .foregroundStyle(p.domeBatteryColor(battery))
                                    Text("\(battery.percent)%").monospacedDigit()
                                    if let indicator = evaluation?.indicator {
                                        BatteryMark(indicator: indicator)
                                    }
                                }.consoleFont(11, weight: .semibold)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Battery \(battery.percent) percent\(battery.charging ? ", charging" : "")")
                            .accessibilityValue(Text(detail ?? ""))
                            .help(detail ?? "Battery status")
                            .popover(isPresented: $showingDetail) {
                                BatteryDetails(percent: battery.percent, charging: battery.charging,
                                               evaluation: evaluation) {
                                    showingDetail = false
                                    if controls.showsConnectedBattery { controls.manage(.data) }
                                }
                                .environment(\.panelTheme, theme)
                            }
                            .onChange(of: model.deviceAddress) { _, _ in showingDetail = false }
                            .onChange(of: controls.canShowPanelDetail) { _, visible in if !visible { showingDetail = false } }
                        }
                    } else {
                        Text("Muffle").consoleFont(17, weight: .bold)
                        Text(model.connection == .connecting ? "Connecting…" : "Disconnected")
                            .consoleFont(11, weight: .medium)
                    }
                }.frame(width: theme == .bloodMoon ? 111 : 137, alignment: .leading)
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    icon(theme == .bloodMoon ? "drop.fill" : p.isDarkDome ? "sun.max.fill" : "moon.fill",
                         "Switch to \(theme.switched(optionDown: false).title)", toggle)
                    icon("gearshape", "Settings", { controls.manage() }).keyboardShortcut(",")
                    icon("xmark", "Close", close)
                }
            }
            .padding(.horizontal, 12).foregroundStyle(p.domeInk)
            if let noticeFor, noticeFor == noticeDevice {
                CalibrationNotice().offset(x: 18).allowsHitTesting(false)
            }
        }.frame(height: ConsoleLayout.dome).clipped()
        .task(id: noticeDevice) {
            guard let noticeDevice,
                  controls.metrics.devices.first(where: { $0.id == noticeDevice })?.calibrationNoticeShown != true
            else { return }
            // Let the panel settle and any queued device refresh finish before claiming the notice.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, controls.calibrationNoticeDevice == noticeDevice,
                  controls.metrics.claimCalibrationNotice(for: noticeDevice) else { return }
            noticeFor = noticeDevice
            AccessibilityNotification.Announcement("Battery calibration complete").post()
            defer { noticeFor = nil }
            try? await Task.sleep(for: .seconds(6))
        }
    }

    private func icon(_ image: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 11, weight: .medium))
                .frame(width: 23, height: 23)
                .background(p.domeControlFill, in: Circle())
                .overlay(Circle().strokeBorder(p.domeControlBorder, lineWidth: 1))
        }.help(label).accessibilityLabel(label)
    }
}

extension XM6Mode {
    init(_ mode: NoiseMode) {
        switch mode {
        case .noiseCancelling: self = .cancel
        case .ambient: self = .ambient
        case .off: self = .off
        }
    }
}

// AppKit bitmap capture does not include a live Metal layer.
private struct StaticHeadphones: View {
    let hardware: SonyHardwareModel
    let mode: XM6Mode?
    let red: Bool

    private func renderSnapshot() -> NSImage {
        let scene = HeadphoneSCNView(frame: NSRect(x: 0, y: 0, width: 264, height: 184))
        scene.configure(hardware: hardware, noiseMode: mode, active: false, bloodMoon: red)
        return scene.snapshot()
    }

    var body: some View {
        if HeadphoneSCNView.supportsMetalRendering {
            Image(nsImage: renderSnapshot()).resizable()
        } else {
            Image(systemName: "headphones")
                .resizable()
                .scaledToFit()
                .padding(36)
                .foregroundStyle(Color.white.opacity(0.35))
        }
    }
}
