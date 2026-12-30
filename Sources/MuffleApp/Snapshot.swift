import AppKit
import MuffleLink
import MuffleWire

/// `MuffleApp --snapshot <file.png> [variant]` renders the real panel with sample data
/// and exits. Used for the README image and for checking the layout without headphones.
@MainActor
enum Snapshot {
    enum Request: Equatable {
        case live, invalid, demo, image(String, String)
    }

    static func request(_ arguments: [String]) -> Request {
        let flags = arguments.indices.filter { arguments[$0].hasPrefix("--snapshot") || arguments[$0].hasPrefix("--demo") }
        guard let flag = flags.first else { return .live }
        guard flags.count == 1 else { return .invalid }
        let values = arguments.dropFirst(flag + 1)
        if arguments[flag] == "--demo", values.isEmpty { return .demo }
        guard arguments[flag] == "--snapshot", values.count <= 2, let path = values.first,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !path.hasPrefix("-") else { return .invalid }
        let variant = values.dropFirst().first ?? "default"
        guard ["default", "ambient", "disconnected", "xm5", "wfxm5", "ult", "unsupported", "warning", "critical"].contains(variant) else { return .invalid }
        return .image(path, variant)
    }

    static func runIfRequested() {
        let mode = request(Array(CommandLine.arguments.dropFirst()))
        let variant: String
        switch mode {
        case .live: return
        case .invalid:
            FileHandle.standardError.write(Data("usage: MuffleApp --demo | --snapshot <file.png> [variant]\n".utf8))
            exit(2)
        case .demo: variant = "default"
        case .image(_, let selected): variant = selected
        }

        let sample = SampleHeadset(variant: variant)
        let model = HeadsetModel(opener: {
            if variant == "disconnected" { throw HeadsetError.openFailed(0) }
            if variant == "unsupported" { throw HeadsetError.notSupported("WH-1000XM4") }
            return sample
        })
        model.connect()
        let deadline = ContinuousClock.now + .seconds(3)
        while model.connection == .connecting, ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard model.connection != .connecting else { exit(1) }

        let controls = SceneController(model: model, sample: true)
        controls.start()
        if mode == .demo {
            let size = PanelSize()
            let vc = CremaWindowController(size: size, loginItem: .offline(), controller: controls)
            _ = vc.view
            let window = PanelWindow(contentViewController: vc)
            window.title = "Muffle · Offline demo"
            window.styleMask = [.borderless]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = Theme.nsGround
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.setContentSize(NSSize(width: 398, height: vc.fittedWindowHeight))
            vc.prepareForDisplay()
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
            withExtendedLifetime(observer) { NSApp.run() }
            exit(0)
        }
        guard case .image(let path, _) = mode else { exit(1) }
        let size = PanelSize()
        size.available = 2000
        let vc = CremaWindowController(size: size, loginItem: .offline(),
                                           controller: controls, snapshot: true)
        let panelSize = vc.layoutForSnapshot()
        let contentView = vc.snapshotContentView
        contentView.removeFromSuperview()
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = Theme.nsGround.cgColor
        contentView.frame = NSRect(origin: .zero, size: panelSize)
        let window = NSWindow(contentRect: contentView.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.nsGround
        window.contentView = contentView
        contentView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        guard let rep = contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds) else { exit(1) }
        contentView.cacheDisplay(in: contentView.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("snapshot: \(error)\n".utf8))
            exit(1)
        }
    }
}

/// The captured XM6 state offline, or sample states for the six-band models.
@MainActor
final class SampleHeadset: HeadsetControl {
    var state = HeadsetState()
    let deviceName: String
    let profile: DeviceProfile
    var onStateChange: ((HeadsetState) -> Void)?
    var onClose: ((HeadsetError) -> Void)?
    let isClosed = false
    let address = "snapshot-device"
    lazy var coordinator: HeadsetCoordinator? = HeadsetCoordinator.simulated(
        state: { [unowned self] in state },
        publish: { [unowned self] in
            state = $0
            onStateChange?($0)
        }
    )

    init(variant: String) {
        switch variant {
        case "xm5": profile = .wh1000xm5
        case "wfxm5": profile = .wf1000xm5
        case "ult": profile = .ultWear
        default: profile = .wh1000xm6
        }
        deviceName = profile.id
        state.model = profile.id
        if profile == .ultWear {
            state.codec = .aac
            state.firmware = "2.1.0"
            state.battery = Battery(percent: 77, charging: false)
            state.noise = NoiseControl(mode: .noiseCancelling, ambientLevel: 20)
            state.equalizerCapability = EqualizerCapability(
                bandCount: 6, levelSteps: 21, presets: profile.presets.sorted().map { EqualizerPreset(code: $0) })
            state.equalizer = EqualizerSetting(
                body: [0x57, 3, 0xA0, 1, 6, 17, 12, 8, 11, 13, 15], center: 10, layout: .ultSixBand)
            return
        }
        if profile.equalizer == .clearBassSixBand {
            state.codec = .ldac
            state.firmware = "2.5.1"
            state.noise = NoiseControl(mode: .noiseCancelling, ambientLevel: 15)
            state.equalizerCapability = EqualizerCapability(
                bandCount: 6, levelSteps: 21,
                presets: [0x00, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0xA0].map { EqualizerPreset(code: $0) })
            state.equalizer = EqualizerSetting(preset: 0x16, bands: [5, 3, 0, 0, 1, 2])
            state.dsee = true
            if case .earbuds = profile.battery {
                state.earbuds = EarbudBattery(
                    left: Battery(percent: 80, charging: false), right: Battery(percent: 76, charging: false),
                    chargingCase: Battery(percent: 40, charging: true))
            } else {
                state.battery = Battery(percent: 64, charging: false)
            }
            return
        }
        let percent = switch variant {
        case "warning": 30
        case "critical": 15
        default: 62
        }
        state.battery = Battery(percent: percent, charging: false)
        state.codec = .aac
        state.firmware = "3.1.5"
        state.noise = variant == "ambient"
            ? NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 13)
            : NoiseControl(mode: .noiseCancelling, ambientLevel: 20)
        state.equalizerCapability = EqualizerCapability(
            bandCount: 10, levelSteps: 13,
            presets: [0x00, 0x30, 0x31, 0x32, 0x33, 0x20, 0xA0, 0xA1, 0xA2].map { EqualizerPreset(code: $0) })
        state.bandFrequencies = [31, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        state.equalizer = EqualizerSetting(preset: 0xA1, bands: [6, 6, 6, 4, 0, -4, -3, -2, -1, -2])
        state.dsee = false
        state.speakToChat = false
    }

    func refreshLive() async throws {}
    func setNoise(_ target: NoiseControl) async throws { state.noise = target }
    func selectPreset(_ code: UInt8) async throws { state.equalizer?.preset = code }
    func setManualCurve(_ decibels: [Int]) async throws { state.equalizer = EqualizerSetting(preset: 0xA0, bands: decibels) }
    func setDSEE(_ enabled: Bool) async throws { state.dsee = enabled }
    func close() {}
}
