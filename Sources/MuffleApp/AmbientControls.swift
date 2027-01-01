import SwiftUI
import MuffleLink
import MuffleWire

/// Never apply a drag to a new connection or to a noise mode changed elsewhere.
struct AmbientEdit {
    let edit: PanelEdit
    let revision: Int
    let address: String?
    let initial: NoiseControl
    var value: Double
    var cancelled = false

    @MainActor init(controls: SceneController, noise: NoiseControl) {
        edit = PanelEdit(controls)
        let model = controls.model
        revision = model.controlRevision
        address = model.deviceAddress
        initial = noise
        value = Double(noise.ambientLevel)
    }

    @MainActor func result(model: HeadsetModel, enabled: Bool) -> NoiseControl? {
        guard enabled, !cancelled, edit.permitted, edit.controls.model === model, value.isFinite,
              initial.mode == .ambient, model.liveNoise == initial,
              model.deviceAddress == address, model.controlRevision == revision else { return nil }
        var next = initial
        next.ambientLevel = Int(min(20, max(1, value.rounded())))
        return next == initial ? nil : next
    }
}

struct AmbientControls: View {
    let model: HeadsetModel
    let controls: SceneController
    let noise: NoiseControl
    let disabled: Bool
    @State private var drag: AmbientEdit?

    private var enabled: Bool { !disabled && controls.canEditPanel }

    private func commit(_ edit: AmbientEdit) {
        if let noise = edit.result(model: model, enabled: enabled) { model.setNoise(noise, inheritsLevel: false) }
    }

    var body: some View {
        let value = drag?.cancelled == false ? drag?.value ?? Double(noise.ambientLevel) : Double(noise.ambientLevel)
        HStack(spacing: 7) {
            Text("Ambient")
            Slider(value: Binding(get: { value }, set: { newValue in
                if drag != nil { drag?.value = newValue }
                else {
                    var adjustment = AmbientEdit(controls: controls, noise: noise)
                    adjustment.value = newValue
                    commit(adjustment)
                }
            }), in: 1...20, step: 1, onEditingChanged: { editing in
                if editing {
                    drag = AmbientEdit(controls: controls, noise: noise)
                } else if let edit = drag {
                    drag = nil
                    commit(edit)
                }
            }).accessibilityLabel("Ambient level")
            Text("\(Int(value.rounded()))").monospacedDigit().frame(width: 20)
            SwitchRow(title: "Voice", value: noise.focusOnVoice, toggle: {
                guard enabled, var current = model.liveNoise, current.mode == .ambient else { return }
                current.focusOnVoice.toggle()
                model.setNoise(current, inheritsLevel: true)
            }, compact: true).frame(width: 74)
        }
        .font(.caption).groupSurface(padding: 7).disabled(disabled)
        .onChange(of: disabled) { _, flag in if flag { drag?.cancelled = true } }
        .onChange(of: noise) { _, _ in drag?.cancelled = true }
        .onDisappear { drag = nil }
    }
}
