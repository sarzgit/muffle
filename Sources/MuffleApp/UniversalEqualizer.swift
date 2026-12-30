import SwiftUI
import MuffleLink
import MuffleWire

/// Only EQ-related state participates in invalidation. A battery update must not end a drag.
struct EqualizerInput: Equatable {
    let edit: PanelEdit
    private let address: String?
    private let revision: Int
    private let selections: Int
    private let profile: DeviceProfile
    private let capability: EqualizerCapability?
    private let frequencies: [Int]?
    let setting: EqualizerSetting
    let layout: DeviceProfile.EqualizerLayout
    let available: Bool

    @MainActor
    init?(_ controls: SceneController) {
        let model = controls.model
        guard let layout = model.profile.equalizer, let setting = model.state.equalizer,
              layout != .ultSixBand || model.state.equalizerCapability != nil else { return nil }
        edit = PanelEdit(controls)
        address = model.deviceAddress
        revision = model.controlRevision
        selections = model.presetSelections
        profile = model.profile
        capability = model.state.equalizerCapability
        frequencies = layout.hasClearBass ? nil : model.state.bandFrequencies
        self.setting = setting
        self.layout = layout
        available = edit.permitted
    }

    private var matchingCapability: Bool {
        capability?.bandCount == layout.bandCount && capability?.levelSteps == Int(layout.maxLevel) + 1
    }

    var presets: [EqualizerPreset] {
        guard matchingCapability, let capability else { return [] }
        var seen = Set<UInt8>()
        return capability.presets.filter { profile.presets.contains($0.code) && seen.insert($0.code).inserted }
    }

    var limit: Int { Int(layout.maxLevel) / 2 }

    var labels: [String] {
        layout.hasClearBass ? Equalizer.clearBassLabels : (frequencies ?? []).map(Equalizer.label)
    }

    var hasGraph: Bool {
        let count = layout.hasClearBass ? Equalizer.clearBassLabels.count : frequencies?.count
        return count == layout.bandCount && setting.bands.count == layout.bandCount
            && (capability == nil || matchingCapability)
            && setting.bands.allSatisfy { (-limit...limit).contains($0) }
    }

    var editable: Bool {
        available && hasGraph && (layout != .ultSixBand ||
            capability?.presets.contains { $0.code == Equalizer.manualPreset } == true)
    }

    func spokenLabel(_ index: Int) -> String {
        if let frequencies { return "\(frequencies[index]) hertz" }
        let label = labels[index]
        if index == 0 { return "Clear Bass" }
        return label.hasSuffix("k") ? "\(label.dropLast()) kilohertz" : "\(label) hertz"
    }
}

@MainActor
struct EqualizerEditor {
    struct Preview {
        let source: EqualizerInput
        let index: Int
        let gain: CGFloat
    }

    // Match the front edge of EqualizerTerrainCanvas, excluding its receding ribbon.
    static let height: CGFloat = 76
    private(set) var preview: Preview?
    private(set) var suspended = true
    private var tracking = false

    mutating func setSuspended(_ value: Bool) {
        suspended = value
        if value { cancel() }
    }

    mutating func cancel() {
        // Ignore subsequent changes from this same pointer sequence until lift or gesture reset.
        preview = nil
    }

    mutating func resetGesture() {
        cancel()
        tracking = false
    }

    mutating func drag(_ index: Int, y: CGFloat, source: EqualizerInput) {
        let starting = !tracking
        tracking = true
        guard !suspended, source.editable, source.setting.bands.indices.contains(index), y.isFinite,
              starting || (preview?.source == source && preview?.index == index) else {
            cancel()
            return
        }
        let top: CGFloat = 23
        let bottom = Self.height - 8
        let unit = 1 - 2 * (y - top) / (bottom - top)
        preview = Preview(source: source, index: index, gain: min(1, max(-1, unit)) * CGFloat(source.limit))
    }

    mutating func release(_ model: HeadsetModel) {
        defer { resetGesture() }
        guard let preview else { return }
        commit(preview.index, gain: Int(preview.gain.rounded()), source: preview.source, model: model)
    }

    func arrow(_ key: KeyEquivalent, index: Int, source: EqualizerInput, model: HeadsetModel) {
        guard key == .upArrow || key == .downArrow else { return }
        adjust(key == .upArrow ? .increment : .decrement, index: index, source: source, model: model)
    }

    func adjust(_ direction: AccessibilityAdjustmentDirection, index: Int, source: EqualizerInput, model: HeadsetModel) {
        guard !tracking, source.editable, source.setting.bands.indices.contains(index) else { return }
        let step: Int
        switch direction {
        case .increment: step = 1
        case .decrement: step = -1
        @unknown default: return
        }
        commit(index, gain: source.setting.bands[index] + step, source: source, model: model)
    }

    private func commit(_ index: Int, gain: Int, source: EqualizerInput, model: HeadsetModel) {
        // A notification or scene can reach the model before SwiftUI redraws the panel.
        guard !suspended, source.editable, source.edit.permitted, source.edit.controls.model === model,
              EqualizerInput(source.edit.controls) == source else { return }
        var bands = source.setting.bands
        bands[index] = min(source.limit, max(-source.limit, gain))
        if bands != source.setting.bands { model.setCurve(bands) }
    }

    mutating func select(_ code: UInt8, source: EqualizerInput, model: HeadsetModel) {
        guard !suspended, source.available, source.edit.permitted, source.edit.controls.model === model,
              EqualizerInput(source.edit.controls) == source,
              source.presets.contains(where: { $0.code == code }) else { return }
        cancel()
        model.selectPreset(code)
    }
}

struct UniversalEqualizer: View {
    let controls: SceneController
    private var model: HeadsetModel { controls.model }
    private var disabled: Bool { !controls.canEditPanel }
    @Environment(\.panelTheme) private var theme
    @State private var editor = EqualizerEditor()
    @State private var hovered: Int?
    @FocusState private var focused: Int?
    @GestureState private var dragging = false

    var body: some View {
        let source = EqualizerInput(controls)
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text("Equalizer").consoleFont(11, weight: .semibold).foregroundStyle(theme.palette.text)
                Spacer(minLength: 0)
                if let source { header(source) }
            }
            .lineLimit(1)
            .frame(minHeight: 16)

            if let source, source.hasGraph {
                graph(source)
                    .disabled(!source.editable)
                    .opacity(source.editable ? 1 : 0.5)
            } else {
                Text("Unavailable").consoleFont(11, weight: .medium)
                    .foregroundStyle(theme.palette.quiet).frame(maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .groupSurface(padding: 8, cornerRadius: 9)
        .disabled(disabled)
        .opacity(disabled ? 0.65 : 1)
        .onAppear {
            editor.resetGesture()
            editor.setSuspended(disabled)
        }
        .onChange(of: disabled) { _, value in editor.setSuspended(value) }
        .onChange(of: source) { _, _ in editor.cancel() }
        .onChange(of: dragging) { _, active in if !active { editor.resetGesture() } }
        .onDisappear {
            editor.setSuspended(true)
            hovered = nil
        }
    }

    @ViewBuilder private func header(_ source: EqualizerInput) -> some View {
        let p = theme.palette
        if let preview = editor.preview, preview.source == source {
            let gain = Int(preview.gain.rounded())
            let label = source.labels[preview.index]
            let frequency = label.hasSuffix("k") ? "\(label.dropLast()) kHz" : "\(label) Hz"
            Text("\(label == "Bass" ? "Clear Bass" : frequency) \(gain > 0 ? "+" : "")\(gain) dB")
                .consoleFont(10, weight: .semibold, design: .monospaced)
                .minimumScaleFactor(0.8)
                .foregroundStyle(p.hotAccent ?? p.accent)
        } else {
            let presets = source.presets
            let code = source.setting.preset
            let name = presets.first { $0.code == code }?.name ?? EqualizerPreset(code: code).name
            Menu {
                ForEach(presets) { preset in
                    Button { editor.select(preset.code, source: source, model: model) } label: {
                        if preset.code == code { Label(preset.name, systemImage: "checkmark") }
                        else { Text(preset.name) }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(name).consoleFont(10, weight: .semibold)
                    Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
                }
                .foregroundStyle(p.accent)
                .frame(minHeight: 16)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: 116, alignment: .trailing)
            .disabled(!source.available || presets.isEmpty)
            .accessibilityLabel("Equalizer preset, \(name)")
        }
    }

    private func graph(_ source: EqualizerInput) -> some View {
        let p = theme.palette
        let preview = editor.preview.flatMap { $0.source == source ? $0 : nil }
        let active = preview?.index ?? hovered ?? focused
        let bands = source.setting.bands
        let gains = bands.indices.map { index in
            if let preview, preview.index == index { return preview.gain }
            return CGFloat(bands[index])
        }
        let peak = gains.max() ?? 0
        let peakIndex = gains[2] == peak ? 2 : gains.firstIndex(of: peak)
        let hot: Int? = p.hotAccent == nil ? nil : (active ?? peakIndex)
        let labels = source.labels

        return ZStack(alignment: .topLeading) {
            EqualizerTerrainCanvas(gains: gains, palette: p, activeBand: active, hotBand: hot, limit: CGFloat(source.limit))
                .frame(height: EqualizerEditor.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                ForEach(bands.indices, id: \.self) { index in
                    band(index, source: source, label: labels[index], gain: Int(gains[index].rounded()),
                         active: active == index, hot: hot == index)
                }
            }
            .padding(.trailing, 13)
        }
    }

    private func band(_ index: Int, source: EqualizerInput, label: String, gain: Int, active: Bool, hot: Bool) -> some View {
        let p = theme.palette
        let color = hot ? (p.hotAccent ?? p.text) : (active ? p.text : p.quiet)
        return VStack(spacing: 3) {
            Color.clear
                .frame(height: EqualizerEditor.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { event in editor.drag(index, y: event.location.y, source: source) }
                    .onEnded { event in
                        guard editor.preview != nil else { editor.resetGesture(); return }
                        editor.drag(index, y: event.location.y, source: source)
                        editor.release(model)
                    })
            Text(label)
                .underline(focused == index)
                .consoleFont(8.5, weight: hot || active ? .semibold : .regular, design: .monospaced)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .foregroundStyle(color)
                .frame(height: 12)
        }
        .frame(maxWidth: .infinity)
        .onHover { inside in
            if inside { hovered = index }
            else if hovered == index { hovered = nil }
        }
        .focusable(source.editable && !disabled)
        .focusEffectDisabled()
        .focused($focused, equals: index)
        .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { key in
            editor.arrow(key.key, index: index, source: source, model: model)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(source.spokenLabel(index))
        .accessibilityValue("\(gain) decibels")
        .accessibilityAdjustableAction { editor.adjust($0, index: index, source: source, model: model) }
        .help("\(source.spokenLabel(index)), \(gain) dB")
    }
}
