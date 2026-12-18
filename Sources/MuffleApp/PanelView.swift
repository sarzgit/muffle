import AppKit
import MuffleLink
import MuffleWire
import SwiftUI

/// Where owners of other models report how Muffle works for them.
let testerFormURL = URL(string: "https://github.com/sarzgit/muffle/issues/new?template=model-support.yml")!

struct PanelView: View {
    let model: HeadsetModel
    let loginItem: LoginItem
    /// Live updater controller; nil in snapshots, which don't start Sparkle.
    var updates: UpdateController?
    /// Snapshots show the button without creating an updater.
    var showUpdatesButton = false
    let controller: SceneController
    @State private var batteryInfo = false

    init(model: HeadsetModel, loginItem: LoginItem, updates: UpdateController? = nil,
         showUpdatesButton: Bool = false, controller: SceneController? = nil) {
        self.model = model
        self.loginItem = loginItem
        self.updates = updates
        self.showUpdatesButton = showUpdatesButton
        self.controller = controller ?? SceneController(model: model, sample: true)
    }

    static let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.gap) {
            if controller.showHistory {
                HistoryView(metrics: controller.metrics, onBack: { controller.showHistory = false })
            } else if model.isConnected {
                header
                if controller.supported { SceneStrip(controller: controller) }
                Group {
                    if let noise = model.state.noise {
                        NoiseSection(noise: noise, model: model)
                    }
                    if model.state.equalizer != nil { equalizer }
                    if model.state.dsee != nil { extras }
                }
                .id(model.controlRevision)
                .disabled(controller.busy)
                if controller.supported { ListenButtons(controller: controller) }
            } else if case .notSupported(let name) = model.connection {
                notSupported(name)
            } else {
                unavailable
            }
            if let issue = controller.issue ?? controller.library.storageError {
                HStack(alignment: .firstTextBaseline) {
                    Text(issue).fixedSize(horizontal: false, vertical: true).foregroundStyle(Theme.warning)
                    if controller.issue != nil {
                        Spacer()
                        Button("Dismiss") { controller.dismissIssue() }.buttonStyle(.link)
                    }
                }.font(.system(size: 11))
            }
            HStack {
                if !controller.showHistory {
                    Button {
                        controller.showHistory = true
                    } label: {
                        let today = controller.metrics.todayLabel
                        Label(today.isEmpty ? "History" : "History · \(today)", systemImage: "chart.bar")
                    }
                }
                Spacer()
                Button("Manage…") { controller.manage() }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 4)
            Divider()
            footer
        }
        .padding(Theme.gutter)
        .frame(width: 320)
        .background(Theme.ground)
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .onAppear {
            // macOS gives keyboard focus to the first focusable view (the EQ) when the panel opens,
            // which draws its focus outline before anyone has touched the keyboard. Start with
            // nothing focused; Tab still moves focus to the EQ and shows the outline.
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
        }
        .onChange(of: model.isConnected) { _, connected in
            // When opening immediately while still connecting, the EQ mounts once connected and
            // AppKit would otherwise hand it initial focus.
            if connected {
                DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(model.state.model ?? model.deviceName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .help(model.state.firmware.map { "Firmware \($0)" } ?? "")
                if let codec = model.state.codec { chip(codec.name).accessibilityLabel("Codec \(codec.name)") }
                if model.profile.status == .untested {
                    // Built from public protocol notes; owners can report how it works.
                    Link(destination: testerFormURL) { chip("Untested", color: Theme.warning) }
                        .help("Not yet tested with this model. Click to report how it works.")
                }
                Spacer(minLength: 8)
                if let battery = model.state.battery {
                    if controller.supported {
                        Button { batteryInfo.toggle() } label: { batteryLabel(battery, title: nil) }
                            .buttonStyle(.plain)
                            .popover(isPresented: $batteryInfo) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(controller.metrics.batteryDetail ?? "Manage battery learning in Data.")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button("Manage…") { batteryInfo = false; controller.manage() }
                                }.padding(14).frame(width: 230)
                            }
                    } else { batteryLabel(battery, title: nil) }
                }
            }
            if controller.supported, let label = controller.metrics.batteryLabel {
                Text(label).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let buds = model.state.earbuds {
                HStack(spacing: 14) {
                    if let left = buds.left { batteryLabel(left, title: "L") }
                    if let right = buds.right { batteryLabel(right, title: "R") }
                    Spacer(minLength: 0)
                    if let chargingCase = buds.chargingCase { batteryLabel(chargingCase, title: "Case") }
                }
            }
        }
        .field()
    }

    private func chip(_ text: String, color: Color = Theme.secondary) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.fieldRaised, in: RoundedRectangle(cornerRadius: 3))
    }

    private func batteryLabel(_ battery: Battery, title: String?) -> some View {
        HStack(spacing: 5) {
            if let title {
                Text(title).font(.system(size: 11)).foregroundStyle(Theme.secondary)
            }
            Image(systemName: batterySymbol(battery))
                .font(.system(size: 13))
            Text("\(battery.percent)%")
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .monospacedDigit()
        }
        .foregroundStyle(batteryColor(battery))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title.map { "\($0) " } ?? "")battery \(battery.percent) percent\(battery.charging ? ", charging" : "")")
    }

    private func batterySymbol(_ battery: Battery) -> String {
        if battery.charging { return "battery.100percent.bolt" }
        switch battery.percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private func batteryColor(_ battery: Battery) -> Color {
        if battery.charging { return Theme.text }
        if battery.percent <= 15 { return Theme.critical }
        if battery.percent <= 30 { return Theme.warning }
        return Theme.secondary
    }

    // MARK: - Equalizer

    private var equalizer: some View {
        let setting = model.state.equalizer!
        let capability = model.state.equalizerCapability
        let presets = capability?.presets ?? []
        let current = presets.first { $0.code == setting.preset } ?? EqualizerPreset(code: setting.preset)
        let layout = model.profile.equalizer
        let labels = layout == .clearBassSixBand
            ? Equalizer.clearBassLabels : (model.state.bandFrequencies ?? []).map(Equalizer.label)

        return VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack(alignment: .firstTextBaseline) {
                Theme.label("Equalizer")
                Spacer()
                Menu {
                    ForEach(presets) { preset in
                        Button {
                            model.selectPreset(preset.code)
                        } label: {
                            if preset.code == setting.preset {
                                Label(preset.name, systemImage: "checkmark")
                            } else {
                                Text(preset.name)
                            }
                        }
                    }
                } label: {
                    Text(current.name)
                        .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Equalizer preset, \(current.name)")
            }
            // The editor only appears when the curve has exactly the band count the safety gate accepts.
            if let layout, setting.bands.count == layout.bandCount, labels.count == layout.bandCount {
                EqualizerGraph(
                    bands: setting.bands,
                    preset: setting.preset,
                    presetSelections: model.presetSelections,
                    labels: labels,
                    range: capability?.center ?? Int(layout.maxLevel) / 2,
                    onCommit: { model.setCurve($0) })
            }
        }
        .field()
    }

    // MARK: - DSEE
    // Speak-to-Chat is read-only (its setter shares F8 with factory reset), so the panel leaves it
    // out; `muffle status` still shows it.

    private var extras: some View {
        SwitchRow(
            title: "DSEE Extreme",
            isOn: Binding(get: { model.state.dsee ?? false }, set: { model.setDSEE($0) }))
            .field()
    }

    // MARK: - Not connected

    private var unavailable: some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Symbols.headphones(connected: false))
                    .foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
                Text(statusText)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.connection != .connecting {
                Button("Try again") { model.connect() }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    private var statusText: String {
        switch model.connection {
        case .idle, .connecting: return "Connecting…"
        case .connected, .notSupported: return ""
        case .unavailable(let reason): return reason
        }
    }

    /// Sony headphones Muffle found but can't control yet.
    private func notSupported(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "headphones")
                    .foregroundStyle(Theme.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(name) isn't supported yet")
                        .font(.system(size: 12, weight: .medium))
                    Text("At the moment, support is verified for the WH-1000XM6.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Link("Help test it", destination: testerFormURL)
                    .font(.system(size: 11))
                Spacer()
                Button("Try again") { model.connect() }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = model.message ?? loginItem.error {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(2)
            }
            ViewThatFits(in: .horizontal) {
                HStack { loginControls; Spacer(minLength: 6); appControls }
                VStack(alignment: .leading, spacing: 5) {
                    HStack { loginControls }
                    HStack { appControls }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder private var loginControls: some View {
        Toggle("Open at login", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.set($0) }))
            .toggleStyle(.checkbox)
            .disabled(controller.sample)
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
        if loginItem.needsApproval && !controller.sample {
            Button("Allow in Settings") { loginItem.openSettings() }
                .buttonStyle(.link)
                .font(.system(size: 11))
        }
    }

    @ViewBuilder private var appControls: some View {
        if updates != nil || showUpdatesButton {
            let available = updates?.updateAvailable ?? false
            Button(available ? "Update available" : "Updates…") { updates?.check() }
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: available ? .semibold : .regular))
                .foregroundStyle(available ? Theme.accent : Theme.secondary)
                .help(available ? "A new version of Muffle is ready to install" : "Muffle \(Self.appVersion). Check for updates")
        }
        Button("Quit") { NSApplication.shared.terminate(nil) }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .foregroundStyle(Theme.secondary)
            .keyboardShortcut("q")
    }
}

/// Mode selector, plus level and Focus on Voice in Ambient Sound.
private struct NoiseSection: View {
    let noise: NoiseControl
    let model: HeadsetModel

    @State private var level: Double = 10
    @State private var dragging = false
    @State private var sendTask: Task<Void, Never>?
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            Theme.label("Noise control")
            HStack(spacing: 2) {
                modeButton(.off, title: "Off", symbol: "circle.slash")
                modeButton(.noiseCancelling, title: "Cancel", symbol: "waveform.slash")
                modeButton(.ambient, title: "Ambient", symbol: "ear")
            }
            .padding(2)
            .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.radius - 1))
            if noise.mode == .ambient {
                VStack(spacing: Theme.rowGap) {
                    HStack(spacing: 10) {
                        // Continuous track (a stepped one draws 21 tick marks); rounded on release.
                        // Sends are scheduled from the binding, so only the user's own changes (keyboard,
                        // VoiceOver) send, never updates that come from the headphones.
                        Slider(value: Binding(get: { level }, set: { newValue in
                            level = newValue
                            if !dragging { scheduleSend(level: min(max(Int(newValue.rounded()), 1), 20)) }
                        }), in: 1...20) { editing in
                            dragging = editing
                            sendTask?.cancel()
                            sendTask = nil
                            if !editing {
                                level = level.rounded()
                                send(level: Int(level))
                            }
                        }
                        .tint(Theme.accent)
                        .accessibilityLabel("Ambient level")
                        .accessibilityValue("\(Int(level.rounded()))")
                        Text("\(Int(level.rounded()))")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .frame(width: 22, alignment: .trailing)
                            .accessibilityHidden(true)
                    }
                    SwitchRow(title: "Focus on Voice", isOn: Binding(
                        get: { noise.focusOnVoice },
                        set: { var next = noise; next.focusOnVoice = $0; model.setNoise(next) }
                    ))
                }
                .transition(.opacity)
            }
        }
        .field()
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: noise.mode)
        .onAppear { level = Double(noise.ambientLevel) }
        .onChange(of: noise.ambientLevel) { _, newLevel in
            if !dragging && sendTask == nil { level = Double(newLevel) }
        }
        .onChange(of: noise.mode) { _, _ in
            // A change still waiting to be sent is dropped with the mode switch; show the real level.
            sendTask?.cancel()
            sendTask = nil
            level = Double(noise.ambientLevel)
        }
        .onDisappear {
            sendTask?.cancel()
            sendTask = nil
        }
    }

    private func scheduleSend(level target: Int) {
        sendTask?.cancel()
        guard let current = model.state.noise, current.mode == .ambient, target != current.ambientLevel else {
            sendTask = nil
            return
        }
        sendTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            sendTask = nil
            level = Double(target)
            send(level: target)
        }
    }

    private func send(level: Int) {
        guard var next = model.state.noise, next.mode == .ambient else { return }
        next.ambientLevel = level
        if next != model.state.noise { model.setNoise(next) }
    }

    private func modeButton(_ mode: NoiseMode, title: String, symbol: String) -> some View {
        let selected = noise.mode == mode
        return Button {
            guard !selected else { return }
            var next = noise
            next.mode = mode
            if mode == .ambient { next.focusOnVoice = model.lastFocusOnVoice }
            model.setNoise(next)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Theme.accent : Theme.secondary)
                    .frame(height: 16)
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.text : Theme.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background {
                // The highlight slides between modes, so the change reads as one selection moving.
                if selected {
                    RoundedRectangle(cornerRadius: Theme.radius - 3)
                        .fill(Theme.fieldRaised)
                        .matchedGeometryEffect(id: "mode", in: selection)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode == .off ? "Noise control off" : mode == .noiseCancelling ? "Noise cancelling" : "Ambient sound")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Label on the left, switch on the right, aligned with the other rows.
private struct SwitchRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.accent)
        }
        .frame(minHeight: Theme.rowHeight)
    }
}
