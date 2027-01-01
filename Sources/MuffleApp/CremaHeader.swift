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
              model.liveBattery != nil,
              connectedBattery?.phase == .complete else { return nil }
        return metrics.connectedDeviceID
    }
}

extension PanelPalette {
    @MainActor
    func domeBatteryColor(_ battery: Battery) -> Color {
        if let pres = BloodUIStateBridge.batteryPresentation(
            percent: battery.percent,
            charging: battery.charging,
            isDarkDome: isDarkDome
        ) {
            switch pres.dome_color_code {
            case 1: return Color(nsColor: Theme.nsWarning)
            case 2: return Color(nsColor: Theme.nsCritical)
            case 3: return Color(hex: 0x804000)
            case 4: return Color(hex: 0xA31911)
            default: return domeInk
            }
        }
        guard !battery.charging, battery.percent <= 30 else { return domeInk }
        if isDarkDome { return Color(nsColor: BatteryPresentation.color(battery)) }
        return battery.percent <= 15 ? Color(hex: 0xA31911) : Color(hex: 0x804000)
    }
}

struct CremaHeader: View {
    let model: HeadsetModel
    let controls: SceneController
    let snapshot: Bool
    let close: () -> Void
    let toggle: () -> Void
    @Environment(\.panelTheme) private var theme

    private var p: PanelPalette { theme.palette }

    var body: some View {
        ZStack {
            RadialGradient(colors: [p.domeInner, p.domeMid, p.domeOuter],
                           center: UnitPoint(x: 0.58, y: 0.46), startRadius: 8, endRadius: 210)
            DomeDragArea().accessibilityHidden(true)
            if model.isConnected {
                if theme == .bloodMoon {
                    Circle().fill(p.domeFill.opacity(0.65)).frame(width: 86).offset(x: 18)
                }
                let hardware = SonyHardwareModel(modelName: model.profile.id)
                let mode = model.liveNoise.map { XM6Mode($0.mode) }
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
                        Text([model.liveCodec?.name, model.liveFirmware].compactMap { $0 }.joined(separator: " · "))
                            .consoleFont(9, weight: .semibold, design: .monospaced)
                            .lineLimit(1).foregroundStyle(p.domeMuted)
                        Text(model.profile.id).consoleFont(13.5, weight: .bold).minimumScaleFactor(0.7).lineLimit(1)
                        if model.profile.status == .untested {
                            Text("Untested").consoleFont(10, weight: .semibold)
                        }
                        CremaBatteryControl(model: model, controls: controls)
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
            CremaCalibrationNoticeOverlay(controls: controls)
        }.frame(height: ConsoleLayout.dome).clipped()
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

/// Isolated battery pill subview (#32) so periodic battery updates only re-evaluate this control
/// without re-evaluating the dome header, 3D headphone view, EQ, or scenes.
private struct CremaBatteryControl: View {
    let model: HeadsetModel
    let controls: SceneController
    @State private var showingDetail = false
    @Environment(\.panelTheme) private var theme

    var body: some View {
        let p = theme.palette
        if let battery = model.liveBattery {
            let evaluation = controls.connectedBattery
            let detail = evaluation?.detail ?? evaluation?.progressTitle
            Button { showingDetail.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: BatteryPresentation.symbol(battery))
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
    }
}

/// Isolated calibration completion banner watcher (#32) so `calibrationNoticeDevice` checks
/// stay decoupled from the main dome header.
private struct CremaCalibrationNoticeOverlay: View {
    let controls: SceneController
    @State private var noticeFor: String?

    var body: some View {
        let noticeDevice = controls.calibrationNoticeDevice
        Group {
            if let noticeFor, noticeFor == noticeDevice {
                CalibrationNotice().offset(x: 18).allowsHitTesting(false)
            }
        }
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

    var body: some View {
        let scene = HeadphoneSCNView(frame: NSRect(x: 0, y: 0, width: 264, height: 184))
        scene.configure(hardware: hardware, noiseMode: mode, active: false, bloodMoon: red)
        return Image(nsImage: scene.snapshot()).resizable()
    }
}
