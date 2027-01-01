import SwiftUI
import MuffleLink
import MuffleWire

extension PanelTheme {
    // Only the offline snapshot path uses a theme override. No preference writes.
    static var snapshotSelection: Self {
        Self(rawValue: ProcessInfo.processInfo.environment["MUFFLE_SNAPSHOT_THEME"] ?? "") ?? .crema
    }

    static func selected(_ raw: String?) -> Self {
        raw.flatMap(Self.init(rawValue:)) ?? .crema
    }
}

struct CremaPanel: View {
    let controls: SceneController
    let login: LoginItem
    let updates: UpdateController?
    let snapshot: Bool
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    @AppStorage(PanelTheme.storageKey) private var saved = PanelTheme.crema.rawValue

    private var model: HeadsetModel { controls.model }
    var theme: PanelTheme {
        if controls.sample {
            return snapshot ? PanelTheme.snapshotSelection : controls.sampleTheme
        }
        return PanelTheme.selected(saved)
    }

    private var p: PanelPalette { theme.palette }
    private var disabled: Bool { !controls.canEditPanel }

    private func toggle() {
        let next = theme.switched(optionDown: (NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags).contains(.option))
        selectTheme(next)
    }

    func selectTheme(_ next: PanelTheme) {
        if controls.sample { controls.sampleTheme = next } else { saved = next.rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            CremaHeader(model: model, controls: controls, snapshot: snapshot, close: close, toggle: toggle)
            VStack(spacing: ConsoleLayout.railGap) {
                if controls.showHistory {
                    CremaHistory(controls: controls, revision: controls.metrics.dataRevision)
                        .frame(maxWidth: .infinity)
                } else if model.isConnected {
                    connected
                } else {
                    offline
                }
                messages
                footer
            }
            .padding(.horizontal, ConsoleLayout.inset)
            .padding(.top, ConsoleLayout.topGap)
            .padding(.bottom, 9)
        }
        .buttonStyle(.plain)
        .panelFont(.body, weight: .medium)
        .foregroundStyle(p.text)
        .tint(p.accent)
        .frame(width: min(482, ceil(398 * type.panelScale)))
        .fixedSize(horizontal: false, vertical: true)
        .background(p.ground)
        .overlay {
            if theme == .bloodMoon && controls.animatePanel && controls.supported && model.liveNoise != nil && !controls.showHistory {
                BloodMoonDrips().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .environment(\.panelTheme, theme)
        .environment(\.colorScheme, .dark)
        .onChange(of: controls.showHistory) { _, showing in
            if showing && controls.quickSource == .panel { controls.release() }
        }
    }

    @ViewBuilder private var connected: some View {
        HStack(spacing: ConsoleLayout.railGap) {
            if let value = model.liveNoise {
                noiseRail(value)
            }
            UniversalEqualizer(controls: controls)
                .frame(maxWidth: .infinity)
            if controls.supported {
                SceneStrip(
                    pinned: controls.library.pinnedScenes,
                    selected: controls.selected,
                    disabled: disabled,
                    palette: p,
                    onApply: { controls.apply($0) },
                    onManage: { controls.manage(.scenes) }
                )
                .equatable()
            }
        }.frame(height: ConsoleLayout.railHeight)

        if let earbuds = model.liveEarbuds {
            HStack(spacing: 12) {
                charge("L", earbuds.left)
                charge("R", earbuds.right)
                charge("Case", earbuds.chargingCase)
            }.font(.caption.monospacedDigit()).frame(maxWidth: .infinity).groupSurface(padding: 6)
        }
        if model.profile.status == .untested { supportLink }
        if let noise = model.liveNoise, noise.mode == .ambient {
            AmbientControls(model: model, controls: controls, noise: noise, disabled: disabled)
        }
        if model.profile.hasDSEE, let enabled = model.liveDSEE {
            SwitchRow(title: "DSEE Extreme", value: enabled, toggle: {
                if !disabled { model.setDSEE(!enabled) }
            }, compact: true)
            .disabled(disabled).padding(.horizontal, 10).frame(minHeight: 28).groupSurface(padding: 0)
        }
        if controls.supported {
            QuickListenControls(controls: controls, busy: controls.busy, source: controls.quickSource)
                .frame(height: 32)
        }
    }

    private func charge(_ name: String, _ battery: Battery?) -> some View {
        HStack(spacing: 3) {
            Text(name).foregroundStyle(p.quiet)
            if let battery {
                Text("\(battery.percent)%")
                    .foregroundStyle(battery.percent <= 30 && !battery.charging
                        ? Color(nsColor: BatteryPresentation.color(battery)) : p.text)
                if battery.charging { Image(systemName: "bolt.fill").accessibilityLabel("Charging") }
            } else { Text("N/A") }
        }.accessibilityElement(children: .combine)
    }

    private func noiseRail(_ current: NoiseControl) -> some View {
        VStack(spacing: 3) {
            ForEach(NoiseMode.allCases, id: \.self) { mode in
                let style = XM6Mode(mode)
                let chosen = mode == current.mode
                Button {
                    guard !disabled, var target = model.liveNoise, target.mode != mode else { return }
                    target.mode = mode
                    if mode == .ambient { target.focusOnVoice = model.lastFocusOnVoice }
                    model.setNoise(target, inheritsLevel: true)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: style.symbol).font(.system(size: 11))
                        Text(style.title).consoleFont(9.5, weight: .semibold).minimumScaleFactor(0.75)
                    }
                }
                .buttonStyle(PanelButton(selected: chosen))
                .disabled(disabled)
                .accessibilityLabel(mode == .noiseCancelling ? "Noise cancelling" : style.title)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .padding(3).frame(width: ConsoleLayout.noiseWidth)
        .background(p.bayWell, in: RoundedRectangle(cornerRadius: 9))
    }

    private var supportLink: some View {
        Link("Help test it", destination: URL(string: "https://github.com/sarzgit/muffle/issues/new?template=model-support.yml")!)
            .foregroundStyle(p.accent).font(.caption)
    }

    @ViewBuilder private var offline: some View {
        switch model.connection {
        case .notSupported(let name):
            Text("\(name) isn't supported yet. \(HeadsetError.verifiedModelsMessage)").fixedSize(horizontal: false, vertical: true)
            supportLink
        case .unavailable(let reason):
            Text(reason).fixedSize(horizontal: false, vertical: true)
        default: EmptyView()
        }
        if model.connection != .connecting {
            Button("Connect") { model.connect() }.keyboardShortcut(.defaultAction)
                .buttonStyle(PanelButton(selected: true)).frame(height: 32).disabled(controls.locked)
        }
    }

    @ViewBuilder private var messages: some View {
        if let current = controls.displayedIssue {
            HStack {
                Text(current.text).fixedSize(horizontal: false, vertical: true)
                // Bind button identity and action strictly to the displayed issue generation token
                // so a press on an older error can never dismiss a replacement Quick Listen warning (A-S5-35).
                Button("Dismiss") {
                    controls.dismissIssue(expected: current.token)
                }
                .id(current.token)
            }.font(.caption).foregroundStyle(Ink.amber)
        } else if let storageError = controls.library.storageError {
            Text(storageError).font(.caption).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
        }
        if let error = model.message ?? login.error {
            Text(error).font(.caption).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack(spacing: 5) {
            if !controls.showHistory {
                let today = controls.metrics.todayLabel
                Button(today.isEmpty ? "History" : "History · \(today)") { controls.showHistory = true }
                    .buttonStyle(FooterButton()).disabled(controls.quickSource != nil)
            }
            if controls.supported {
                Menu {
                    ForEach(controls.library.scenes) { scene in
                        Button(scene.name) { controls.apply(scene) }.disabled(disabled)
                    }
                    Divider()
                    Button("Manage scenes") { controls.manage(.scenes) }
                } label: { Image(systemName: "slider.horizontal.3") }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Scenes")
            }
            Spacer(minLength: 1)
            if let updates, updates.updateAvailable {
                Button("Update available", action: updates.check).foregroundStyle(p.accent)
            }
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .buttonStyle(IconFooterButton()).accessibilityLabel("Quit Muffle").help("Quit Muffle")
        }.font(.caption).frame(minHeight: 26)
    }
}

/// Equatable pinned scene strip (#35): skips SwiftUI re-evaluation whenever
/// pinned scenes, active selection, disabled state, and palette are unchanged.
struct SceneStrip: View, Equatable {
    let pinned: [ListeningScene]
    let selected: UUID?
    let disabled: Bool
    let palette: PanelPalette
    let onApply: (ListeningScene) -> Void
    let onManage: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pinned == rhs.pinned
            && lhs.selected == rhs.selected
            && lhs.disabled == rhs.disabled
            && lhs.palette == rhs.palette
    }

    var body: some View {
        VStack(spacing: 4) {
            ForEach(pinned) { scene in
                let chosen = scene.id == selected
                Button { onApply(scene) } label: {
                    HStack(spacing: 4) {
                        SceneIcon(glyph: scene.glyph, size: 13)
                        Text(scene.name).consoleFont(10, weight: .medium).lineLimit(1).minimumScaleFactor(0.8)
                    }
                }
                .buttonStyle(ScenePillButton(selected: chosen)).disabled(disabled)
                .accessibilityAddTraits(chosen ? .isSelected : []).help(scene.name)
            }
            if pinned.isEmpty {
                Button("Scenes", action: onManage).buttonStyle(PanelButton())
            }
        }.frame(width: ConsoleLayout.sceneWidth)
    }
}
