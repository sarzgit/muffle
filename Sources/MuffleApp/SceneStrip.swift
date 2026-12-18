import SwiftUI
import MuffleLink

struct SceneStrip: View {
    let controller: SceneController

    var body: some View {
        let scenes = controller.library.scenes
        let (pinned, extra) = Self.partition(scenes)
        let selected = controller.active == nil ? nil : controller.selected
        let applying = controller.applying
        let busy = controller.busy

        VStack(spacing: 8) {
            HStack {
                Theme.label("Scenes")
                Spacer()
                if scenes.isEmpty {
                    Button("Create a Scene…") { controller.manage(.scenes) }
                        .buttonStyle(.plain).foregroundStyle(Theme.accent)
                } else if !extra.isEmpty {
                    Menu {
                        ForEach(extra) { scene in
                            Button { controller.apply(scene) } label: {
                                if selected == scene.id {
                                    Label(scene.name, systemImage: "checkmark")
                                } else {
                                    Text(scene.name)
                                }
                            }
                            .accessibilityAddTraits(selected == scene.id ? .isSelected : [])
                            .disabled(busy)
                        }
                        Divider()
                        Button("Manage…") { controller.manage(.scenes) }
                    } label: {
                        if let match = extra.first(where: { $0.id == selected }) {
                            Label(match.name, systemImage: "checkmark").lineLimit(1)
                        } else {
                            Text("More Scenes")
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .frame(maxWidth: 160, alignment: .trailing)
                }
            }
            .font(.system(size: 11, weight: .medium))
            if !pinned.isEmpty {
                HStack(alignment: .top, spacing: 3) {
                    ForEach(pinned) { scene in
                        SceneTile(
                            scene: scene,
                            confirmed: selected == scene.id,
                            applying: applying == scene.id,
                            busy: busy,
                            controller: controller
                        )
                        .equatable()
                    }
                }
                .padding(3)
                .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.radius))
            }
        }
        .field()
    }

    private static func partition(_ scenes: [ListeningScene]) -> (pinned: [ListeningScene], extra: [ListeningScene]) {
        var pinned: [ListeningScene] = []
        var extra: [ListeningScene] = []
        pinned.reserveCapacity(min(scenes.count, 3))
        for scene in scenes {
            if scene.pinned {
                pinned.append(scene)
            } else {
                extra.append(scene)
            }
        }
        return (pinned, extra)
    }
}

private struct SceneTile: View, Equatable {
    let scene: ListeningScene
    let confirmed: Bool
    let applying: Bool
    let busy: Bool
    let controller: SceneController

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scene == rhs.scene
            && lhs.confirmed == rhs.confirmed
            && lhs.applying == rhs.applying
            && lhs.busy == rhs.busy
            && lhs.controller === rhs.controller
    }

    var body: some View {
        Button { controller.apply(scene) } label: {
            VStack(spacing: 5) {
                SceneIcon(glyph: scene.glyph).foregroundStyle(Theme.accent)
                Text(scene.name)
                    .font(.system(size: 11, weight: confirmed ? .semibold : .medium))
                    .foregroundStyle(confirmed ? Theme.text : Theme.secondary)
                    .lineLimit(2).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 40)
            .padding(.vertical, 6)
            .background {
                if confirmed {
                    RoundedRectangle(cornerRadius: 6).fill(Theme.fieldRaised)
                }
            }
            .overlay {
                if confirmed {
                    RoundedRectangle(cornerRadius: 6).stroke(Theme.accent)
                }
            }
            .overlay(alignment: .topTrailing) {
                if confirmed {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.accent).padding(5)
                } else if applying {
                    ProgressView().controlSize(.mini).padding(4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(busy)
        .help(scene.name).accessibilityLabel(scene.name)
        .accessibilityAddTraits(confirmed ? .isSelected : [])
    }
}

struct ListenButtons: View {
    let controller: SceneController
    @GestureState private var dragging = false
    @FocusState private var hasFocus: Bool
    @State private var keyboardHold = false

    var body: some View {
        let held = controller.quickSource == .panel
        let timed = controller.quickSource == .timed
        HStack(spacing: 6) {
            Text(held ? "Release to return" : (timed ? "Quick Listen" : "Hold for Quick Listen"))
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(held ? Theme.fieldRaised : Theme.field, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).updating($dragging) { _, active, _ in active = true })
                .onChange(of: dragging) { _, active in
                    if active && !controller.busy { controller.begin(.panel) }
                    if !active && !keyboardHold { release() }
                }
                .focusable()
                .focused($hasFocus)
                .onChange(of: hasFocus) { _, focused in
                    if !focused && keyboardHold { release() }
                }
                .onChange(of: held) { _, active in
                    if !active { keyboardHold = false }
                }
                .onKeyPress(keys: [.space, .return], phases: [.down, .up]) { event in
                    if event.phase == .down && !controller.busy {
                        keyboardHold = true
                        controller.begin(.panel)
                    } else if event.phase == .up && keyboardHold { release() }
                    return .handled
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Quick Listen")
                .accessibilityHint("Activate for ten seconds, or hold Space while focused.")
                .accessibilityAction { toggleTimer() }
                .onDisappear { release() }
                .disabled(controller.busy && !held)
                .opacity(controller.busy && !held ? 0.55 : 1)
            Button(timed ? "Stop" : "10 sec") { toggleTimer() }
                .buttonStyle(.plain)
                .frame(minWidth: 60, minHeight: 32)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 7))
                .disabled(controller.busy && !timed)
                .accessibilityLabel(timed ? "Stop Quick Listen" : "Quick Listen for ten seconds")
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Theme.accent)
    }

    private func release() {
        keyboardHold = false
        if controller.quickSource == .panel { controller.release() }
    }

    private func toggleTimer() {
        if controller.quickSource == .timed { controller.release() }
        else if !controller.busy { controller.begin(.timed) }
    }
}
