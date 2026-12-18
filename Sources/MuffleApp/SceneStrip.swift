import SwiftUI
import MuffleLink

struct SceneStrip: View {
    let controller: SceneController

    var body: some View {
        let scenes = controller.library.scenes
        let pinned = scenes.filter(\.pinned)
        let extra = scenes.filter { !$0.pinned }
        let selected = controller.selected
        VStack(spacing: 8) {
            HStack {
                Theme.label("Scenes")
                Spacer()
                if scenes.isEmpty {
                    Button("Create a Scene…") { controller.manage() }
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
                            }.disabled(controller.busy)
                        }
                        Divider()
                        Button("Manage…") { controller.manage() }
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
                        let confirmed = selected == scene.id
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
                            .background(confirmed ? Theme.fieldRaised : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(confirmed ? Theme.accent : Color.clear))
                            .overlay(alignment: .topTrailing) {
                                if confirmed {
                                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Theme.accent).padding(5)
                                } else if controller.applying == scene.id {
                                    ProgressView().controlSize(.mini).padding(4)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(controller.busy)
                        .help(scene.name).accessibilityLabel(scene.name)
                        .accessibilityAddTraits(confirmed ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.radius))
            }
        }
        .field()
    }
}

struct ListenButtons: View {
    let controller: SceneController
    @State private var pressed = false

    var body: some View {
        let held = controller.quickSource == .panel
        let timed = controller.quickSource == .timed
        HStack(spacing: 6) {
            Text(held ? "Release to return" : "Hold for Quick Listen")
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(held ? Theme.fieldRaised : Theme.field, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    controller.begin(.panel)
                }.onEnded { _ in release() })
                .focusable()
                .onKeyPress(keys: [.space, .return], phases: [.down, .up]) { event in
                    if event.phase == .down && !pressed {
                        pressed = true
                        controller.begin(.panel)
                    } else if event.phase == .up { release() }
                    return .handled
                }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Quick Listen")
                .accessibilityHint("Activate for ten seconds, or hold Space while focused.")
                .accessibilityAction { toggleTimer() }
                .onDisappear { release() }
            Button(timed ? "Stop" : "10 sec") { toggleTimer() }
                .buttonStyle(.plain)
                .frame(width: 60, height: 32)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 7))
                .disabled(controller.busy && !timed)
                .accessibilityLabel(timed ? "Stop Quick Listen" : "Quick Listen for ten seconds")
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(Theme.accent)
    }

    private func release() {
        pressed = false
        if controller.quickSource == .panel { controller.release() }
    }

    private func toggleTimer() {
        if controller.quickSource == .timed { controller.release() }
        else if !controller.busy { controller.begin(.timed) }
    }
}
