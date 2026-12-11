import MuffleWire
import SwiftUI

/// Ten bands you drag directly. Values change locally while dragging and are sent once on release,
/// so the headphones get one manual-curve write per gesture, not one per pixel.
/// Keyboard: left/right picks a band, up/down changes it.
struct EqualizerGraph: View {
    let bands: [Int]
    /// When the preset changes or is picked again, any edit still waiting to be sent is dropped.
    let preset: UInt8
    let presetSelections: Int
    let labels: [String]
    let range: Int
    let onCommit: ([Int]) -> Void

    @State private var draft: [Int] = []
    @State private var active: Int?
    @State private var focusedBand = 0
    @State private var commitTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    private let graphHeight: CGFloat = 92

    var body: some View {
        let values = draft.count == bands.count ? draft : bands
        VStack(spacing: 6) {
            GeometryReader { geometry in
                let width = geometry.size.width / CGFloat(max(values.count, 1))
                ZStack(alignment: .topLeading) {
                    // Flat line at 0 dB.
                    Rectangle()
                        .fill(Theme.rule)
                        .frame(height: 1)
                        .offset(y: graphHeight / 2)
                    ForEach(values.indices, id: \.self) { index in
                        bandColumn(value: values[index], highlighted: index == active || (focused && index == focusedBand))
                            .frame(width: width, height: graphHeight)
                            .offset(x: CGFloat(index) * width)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Self.spokenLabel(for: labels[index]))
                            .accessibilityValue("\(values[index] > 0 ? "plus " : values[index] < 0 ? "minus " : "")\(abs(values[index])) dB")
                            .accessibilityAdjustableAction { direction in
                                focusedBand = index
                                _ = nudge(direction == .increment ? 1 : -1)
                            }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            guard !values.isEmpty else { return }
                            let index = min(max(Int(drag.location.x / width), 0), values.count - 1)
                            var next = values
                            next[index] = value(at: drag.location.y)
                            draft = next
                            active = index
                            focusedBand = index
                        }
                        .onEnded { _ in
                            active = nil
                            commit(after: 0)
                        }
                )
            }
            .frame(height: graphHeight)

            HStack(spacing: 0) {
                ForEach(labels.indices, id: \.self) { index in
                    Text(labels[index])
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(index == active ? Theme.text : Theme.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Theme.accent.opacity(focused ? 0.6 : 0), lineWidth: 1)
                .padding(-4)
        )
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.upArrow) { nudge(1) }
        .onKeyPress(.downArrow) { nudge(-1) }
        .onChange(of: bands) { _, newBands in
            if active == nil && commitTask == nil { draft = newBands }
        }
        .onChange(of: preset) { _, _ in dropPendingEdit() }
        .onChange(of: presetSelections) { _, _ in dropPendingEdit() }
        .onDisappear { dropPendingEdit() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Equalizer")
    }

    private func bandColumn(value: Int, highlighted: Bool) -> some View {
        let half = graphHeight / 2
        let barHeight = half * CGFloat(abs(value)) / CGFloat(max(range, 1))
        return ZStack {
            Rectangle()
                .fill(highlighted ? Theme.accent : Theme.accent.opacity(0.55))
                .frame(width: 6, height: max(barHeight, 1))
                .offset(y: value >= 0 ? -barHeight / 2 : barHeight / 2)
            Capsule()
                .fill(highlighted ? Theme.text : Theme.accent)
                .frame(width: 14, height: 3)
                .offset(y: -CGFloat(value) / CGFloat(max(range, 1)) * half)
        }
    }

    private static func spokenLabel(for label: String) -> String {
        if label == "Bass" { return "Clear Bass" }
        if label.hasSuffix("k") { return "\(label.dropLast()) kilohertz" }
        return "\(label) hertz"
    }

    private func value(at y: CGFloat) -> Int {
        let fraction = 1 - min(max(y / graphHeight, 0), 1)  // 1 at top, 0 at bottom
        return Int((fraction * CGFloat(range * 2)).rounded()) - range
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !bands.isEmpty else { return .ignored }
        focusedBand = min(max(focusedBand + step, 0), bands.count - 1)
        return .handled
    }

    private func nudge(_ step: Int) -> KeyPress.Result {
        guard bands.indices.contains(focusedBand) else { return .ignored }
        var next = draft.count == bands.count ? draft : bands
        next[focusedBand] = min(max(next[focusedBand] + step, -range), range)
        draft = next
        // Wait for the key presses to settle before writing.
        commit(after: 0.5)
        return .handled
    }

    /// A preset chosen after a keyboard edit wins; the edit is not sent.
    private func dropPendingEdit() {
        commitTask?.cancel()
        commitTask = nil
        draft = bands
    }

    private func commit(after delay: Double) {
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            commitTask = nil
            if draft != bands { onCommit(draft) }
        }
    }
}
