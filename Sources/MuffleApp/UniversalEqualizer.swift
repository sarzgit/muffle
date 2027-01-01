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
        guard let layout = model.profile.equalizer, let setting = model.liveEqualizer,
              layout != .ultSixBand || model.liveEqualizerCapability != nil else { return nil }
        edit = PanelEdit(controls)
        address = model.deviceAddress
        revision = model.controlRevision
        selections = model.presetSelections
        profile = model.profile
        capability = model.liveEqualizerCapability
        frequencies = layout.hasClearBass ? nil : model.liveBandFrequencies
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
        // Fail closed if Blood drag projection traps or rejects (A-S5-17, plan-r6.md:79).
        guard let projected = BloodUIStateBridge.eqDragGain(y: y, height: Self.height, limit: source.limit) else {
            cancel()
            return
        }
        preview = Preview(source: source, index: index, gain: projected.continuous)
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
        // Fail closed on any Blood clamp or changed-mask failure; never fall back to Swift on writes (A-S5-17).
        guard let clamped = BloodUIStateBridge.eqClampBandChecked(gain, limit: source.limit) else { return }
        bands[index] = clamped
        guard let mask = BloodUIStateBridge.eqChangedMaskChecked(previous: source.setting.bands, current: bands),
              mask != 0 else { return }
        model.setCurve(bands)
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
        let focusInfo = BloodUIStateBridge.eqBandFocus(
            gains: gains,
            activeBand: active,
            hasHotAccent: p.hotAccent != nil
        )
        let hot: Int? = focusInfo.hot
        let labels = source.labels

        return ZStack(alignment: .topLeading) {
            EqualizerTerrainCanvas(gains: gains, palette: p, activeBand: active, hotBand: hot, limit: CGFloat(source.limit))
                .frame(height: EqualizerEditor.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                ForEach(bands.indices, id: \.self) { index in
                    BandControl(
                        index: index,
                        source: source,
                        label: labels[index],
                        gain: Int(gains[index].rounded()),
                        active: active == index,
                        hot: hot == index,
                        isFocused: focused == index,
                        disabled: disabled,
                        palette: p,
                        focusBinding: $focused,
                        onHover: { inside in
                            if inside { hovered = index }
                            else if hovered == index { hovered = nil }
                        },
                        onDragChanged: { y in
                            editor.drag(index, y: y, source: source)
                        },
                        onDragEnded: { y in
                            guard editor.preview != nil else { editor.resetGesture(); return }
                            editor.drag(index, y: y, source: source)
                            editor.release(model)
                        },
                        onDragCancelled: {
                            editor.resetGesture()
                        },
                        onArrow: { key in
                            editor.arrow(key, index: index, source: source, model: model)
                        },
                        onAdjust: { direction in
                            editor.adjust(direction, index: index, source: source, model: model)
                        }
                    )
                    .equatable()
                }
            }
            .padding(.trailing, 13)
        }
    }
}

/// Equatable per-band EQ control (#33): during an interactive drag, only the dragged band
/// changes its equatable inputs so SwiftUI skips re-evaluating the untouched bands.
struct BandControl: View, Equatable {
    let index: Int
    let source: EqualizerInput
    let label: String
    let gain: Int
    let active: Bool
    let hot: Bool
    let isFocused: Bool
    let disabled: Bool
    let palette: PanelPalette
    let focusBinding: FocusState<Int?>.Binding
    let onHover: (Bool) -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat) -> Void
    let onDragCancelled: () -> Void
    let onArrow: (KeyEquivalent) -> Void
    let onAdjust: (AccessibilityAdjustmentDirection) -> Void

    @GestureState private var dragging = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.source == rhs.source
            && lhs.label == rhs.label
            && lhs.gain == rhs.gain
            && lhs.active == rhs.active
            && lhs.hot == rhs.hot
            && lhs.isFocused == rhs.isFocused
            && lhs.disabled == rhs.disabled
            && lhs.palette == rhs.palette
    }

    var body: some View {
        let color = hot ? (palette.hotAccent ?? palette.text) : (active ? palette.text : palette.quiet)
        VStack(spacing: 3) {
            Color.clear
                .frame(height: EqualizerEditor.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { event in onDragChanged(event.location.y) }
                    .onEnded { event in onDragEnded(event.location.y) })
            Text(label)
                .underline(isFocused)
                .consoleFont(8.5, weight: hot || active ? .semibold : .regular, design: .monospaced)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
                .foregroundStyle(color)
                .frame(height: 12)
        }
        .frame(maxWidth: .infinity)
        .onHover(perform: onHover)
        .onChange(of: dragging) { _, active in
            if !active { onDragCancelled() }
        }
        .focusable(source.editable && !disabled)
        .focusEffectDisabled()
        .focused(focusBinding, equals: index)
        .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { key in
            onArrow(key.key)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(source.spokenLabel(index))
        .accessibilityValue("\(gain) decibels")
        .accessibilityAdjustableAction(onAdjust)
        .help("\(source.spokenLabel(index)), \(gain) dB")
    }
}
