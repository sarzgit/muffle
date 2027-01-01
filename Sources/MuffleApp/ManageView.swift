import MuffleWire
import SwiftUI

enum ManageTab: String, CaseIterable {
    case scenes = "Scenes"
    case shortcuts = "Shortcuts"
    case overlay = "Overlay"
    case data = "Data"

    @MainActor
    mutating func open(_ destination: ManageTab?, metrics: ListeningMetrics) {
        guard let destination else { return }
        // Only the panel battery popover requests Data explicitly. Reopening
        // Manage normally must keep the user's saved-headset selection.
        if destination == .data {
            guard let connected = metrics.connectedDeviceID else { return }
            metrics.selectedDeviceID = connected
        }
        self = destination
    }
}

struct ManageView: View {
    @Bindable var controller: SceneController
    let loginItem: LoginItem
    let updates: UpdateController
    @AppStorage(PanelTheme.storageKey) private var themeName = PanelTheme.crema.rawValue

    init(
        controller: SceneController,
        loginItem: LoginItem = AppDelegate.loginItem,
        updates: UpdateController = AppDelegate.updates
    ) {
        self.controller = controller
        self.loginItem = loginItem
        self.updates = updates
    }
    private var theme: PanelTheme {
        controller.sample ? controller.sampleTheme : PanelTheme.selected(themeName)
    }

    var themeBinding: Binding<PanelTheme> {
        Binding(get: { theme }, set: { value in
            if controller.sample { controller.sampleTheme = value }
            else { themeName = value.rawValue }
        })
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                Picker("Manage", selection: $controller.manageTab) {
                    ForEach(ManageTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("Done") { controller.closeManage() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("w", modifiers: .command)
            }
            switch controller.manageTab {
            case .scenes:
                SceneManager(controller: controller)
            case .shortcuts:
                if controller.sample {
                    Text("Shortcuts are unavailable in the offline sample.")
                } else {
                    ScrollView { ShortcutSettingsView(center: controller.shortcuts) }
                }
            case .overlay:
                ScrollView {
                    VStack(spacing: Theme.rowGap) {
                        Picker("Panel appearance", selection: themeBinding) {
                            ForEach(theme.appearanceChoices) { option in
                                Text(option.title).tag(option)
                            }
                        }.pickerStyle(.segmented).field()
                        Toggle("Show quick controls overlay", isOn: $controller.overlay)
                            .toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .leading).field()
                        if !controller.sample {
                            LaunchSettings(login: loginItem, updates: updates)
                        }
                    }
                }
            case .data:
                ScrollView { MetricsSettingsView(metrics: controller.metrics) }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(minWidth: 460, idealWidth: 510, minHeight: 360, idealHeight: 470)
        .background(Theme.surfaceGround(for: theme)).foregroundStyle(Theme.text)
        .tint(Theme.accent).preferredColorScheme(.dark)
    }
}

private struct SceneManager: View {
    let controller: SceneController
    @State private var draft: ListeningScene?
    @State private var removing: ListeningScene?

    var body: some View {
        let scenes = controller.library.scenes
        VStack(spacing: 12) {
            if let error = controller.library.storageError {
                Text(error).foregroundStyle(Theme.warning)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(scenes.enumerated()), id: \.element.id) { index, scene in
                        HStack(spacing: 10) {
                            SceneIcon(glyph: scene.glyph).foregroundStyle(Theme.accent)
                            Text(scene.name).lineLimit(2)
                            if scene.pinned {
                                Image(systemName: "pin.fill").font(.caption).foregroundStyle(Theme.secondary)
                                    .accessibilityLabel("Pinned")
                            }
                            Spacer()
                            Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                                .disabled(index == 0).accessibilityLabel("Move \(scene.name) up")
                            Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                                .disabled(index == scenes.count - 1).accessibilityLabel("Move \(scene.name) down")
                            Button("Edit") { draft = scene }
                            Button { removing = scene } label: { Image(systemName: "trash") }
                                .accessibilityLabel("Delete \(scene.name)")
                        }
                        .field()
                    }
                }
            }
            Button {
                draft = ListeningScene(name: "", glyph: .focus, pinned: controller.library.canPin())
            } label: {
                Label("New Scene", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: .command)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .disabled(controller.busy)
        .sheet(item: $draft) { scene in
            SceneEditor(controller: controller, scene: scene)
        }
        .alert("Delete \(removing?.name ?? "Scene")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { scene in
            Button("Delete", role: .destructive) {
                if let updated = controller.library.deleting(id: scene.id) {
                    _ = controller.save(updated)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func move(_ index: Int, by delta: Int) {
        guard let result = controller.library.reordered(from: index, by: delta) else { return }
        _ = controller.save(result)
    }
}

private struct SceneEditor: View {
    let controller: SceneController
    @State var scene: ListeningScene
    @State private var validation = AppValidation()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let others = controller.library.scenes.filter { $0.id != scene.id }
        let atLimit = !controller.library.canPin(excluding: scene.id)
        VStack(alignment: .leading, spacing: 16) {
            TextField("Scene name", text: $scene.name)
                .font(.title3).textFieldStyle(.roundedBorder)
            HStack(spacing: 8) {
                ForEach(SceneGlyph.allCases) { icon in
                    Button { scene.glyph = icon } label: {
                        SceneIcon(glyph: icon).frame(maxWidth: .infinity, minHeight: 36)
                            .background(scene.glyph == icon ? Theme.fieldRaised : Theme.ground,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(scene.glyph == icon ? Theme.accent : .clear))
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .accessibilityLabel(icon.title)
                    .accessibilityAddTraits(scene.glyph == icon ? .isSelected : [])
                    .help(icon.title)
                }
            }
            Toggle("Pin to panel", isOn: $scene.pinned).disabled(atLimit)
            if atLimit { Text("Unpin another Scene to free one of the three slots.").font(.caption) }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
                GridRow {
                    Text("Noise control")
                    Picker("Noise control", selection: $scene.mode) {
                        Text("Unchanged").tag(NoiseMode?.none)
                        Text("Off").tag(NoiseMode.off)
                        Text("Cancel").tag(NoiseMode.noiseCancelling)
                        Text("Ambient").tag(NoiseMode.ambient)
                    }.labelsHidden()
                }
                if scene.mode == .ambient {
                    GridRow {
                        Text("Ambient level")
                        Stepper("\(scene.level)", value: $scene.level, in: NoiseControl.levels)
                    }
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Toggle("Focus on Voice", isOn: $scene.voice)
                    }
                }
                GridRow {
                    Text("Equalizer")
                    Picker("Equalizer", selection: $scene.preset) {
                        Text("Unchanged").tag(UInt8?.none)
                        ForEach(DeviceProfile.wh1000xm6.presets.sorted(), id: \.self) { code in
                            Text(EqualizerPreset(code: code).name).tag(code)
                        }
                    }.labelsHidden()
                }
                GridRow {
                    Text("DSEE Extreme")
                    Picker("DSEE Extreme", selection: $scene.dsee) {
                        Text("Unchanged").tag(Bool?.none)
                        Text("On").tag(true)
                        Text("Off").tag(false)
                    }.labelsHidden()
                }
                if !controller.sample {
                    GridRow {
                        Text("Open app")
                        SceneAppPicker(selection: $scene.application, status: validation)
                    }
                }
            }
            if let error = controller.library.storageError { Text(error).foregroundStyle(Theme.warning) }
            HStack {
                if scene.mode == nil && scene.preset == nil && scene.dsee == nil {
                    Text("Choose a headphone setting.").font(.caption)
                } else if !scene.name.isEmpty && !SceneLibrary.valid(others + [scene]) {
                    Text("Use a unique name up to 48 characters.").font(.caption)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    guard validation.canSave else { return }
                    scene.name = scene.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let values = controller.library.upserting(scene), controller.save(values) {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!validation.canSave || !SceneLibrary.valid(others + [scene]) || controller.busy)
            }
        }
        .padding(20).frame(width: 420)
        .background(Theme.field).foregroundStyle(Theme.text).tint(Theme.accent)
    }
}
