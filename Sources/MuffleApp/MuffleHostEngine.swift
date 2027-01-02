import AppKit
import Darwin
import Foundation
import MuffleLink
import MuffleWire
import Observation
import simd

/// Flat C header snapshot shared between Swift `MuffleHostEngine` and Blood `Blood/MuffleUIKit/host_types.blood`.
/// Exact size: 104 bytes (11 x 4-byte ints + 60 x 1-byte ints), 4-byte aligned, zero implicit padding.
@frozen
package struct MuffleHostHeaderC {
    // 0..43: 11 x 4-byte fields
    package var calCompletedChecks: Int32 = 0
    package var calLearningDone: Int32 = 0
    package var calLearningTotal: Int32 = 0
    package var historyTotalSeconds: UInt32 = 0
    package var stateRevision: UInt32 = 0
    package var controlEpoch: UInt32 = 0
    package var allSceneTotal: UInt32 = 0
    package var historyDeviceCount: UInt32 = 0
    package var historyDeviceIndex: UInt32 = 0
    package var issueGeneration: UInt32 = 0
    package var panelMaxHeight: UInt32 = 0

    // 44..103: 60 x 1-byte fields
    package var connectionState: UInt8 = 0      // 0=idle, 1=connecting, 2=connected, 3=unavailable, 4=notSupported
    package var hardwareCode: UInt8 = 0         // 0=XM6, 1=XM5, 2=WFXM5, 3=ULT
    package var supported: UInt8 = 0
    package var untested: UInt8 = 0
    package var themeCode: UInt8 = 0            // 0=crema, 1=cremaDark, 2=bloodMoon
    package var reducedMotion: UInt8 = 0
    package var toggleRequested: UInt8 = 0      // 0=none, 1=toggle, 2=showIfHidden (Finder/Spotlight reopen)
    package var updateAvailable: UInt8 = 0

    package var hasBattery: UInt8 = 0
    package var batteryPercent: UInt8 = 0
    package var batteryCharging: UInt8 = 0
    package var hasEarbuds: UInt8 = 0
    package var earbudLeftPct: Int8 = -1
    package var earbudLeftCharging: UInt8 = 0
    package var earbudRightPct: Int8 = -1
    package var earbudRightCharging: UInt8 = 0
    package var earbudCasePct: Int8 = -1
    package var earbudCaseCharging: UInt8 = 0

    package var calPhaseKind: UInt8 = 0         // 0=none, 1=calibrating, 2=rechecking, 3=complete
    package var calChecking: UInt8 = 0
    package var calHasRange: UInt8 = 0
    package var calSuppressionKind: UInt8 = 0   // 0=none, 1..12 matching BatteryForecastSuppressionReason
    package var calNoticeActive: UInt8 = 0

    package var hasNoise: UInt8 = 0
    package var noiseMode: UInt8 = 0            // 0=off, 1=nc, 2=ambient
    package var ambientLevel: UInt8 = 10
    package var focusOnVoice: UInt8 = 0
    package var hasDSEE: UInt8 = 0
    package var dseeEnabled: UInt8 = 0

    package var busy: UInt8 = 0
    package var locked: UInt8 = 0
    package var quickSource: UInt8 = 0          // 0=none, 1=panel, 2=shortcut, 3=timed
    package var hasIssue: UInt8 = 0
    package var hasModelMessage: UInt8 = 0

    package var eqHasGraph: UInt8 = 0
    package var eqEditable: UInt8 = 0
    package var eqBandCount: UInt8 = 0
    package var eqLimit: UInt8 = 6
    package var eqPresetCode: UInt8 = 0
    package var eqHasClearBass: UInt8 = 0
    package var eqPresetCount: UInt8 = 0

    package var pinnedSceneCount: UInt8 = 0
    package var activeSceneIndex: Int8 = -1
    package var pinnedSceneGlyph0: UInt8 = 0
    package var pinnedSceneGlyph1: UInt8 = 0
    package var pinnedSceneGlyph2: UInt8 = 0

    package var historySupported: UInt8 = 0
    package var historyPaused: UInt8 = 0
    package var historyEnabled: UInt8 = 0
    package var historyPeriod: UInt8 = 1        // 0=day, 1=week, 2=month
    package var historyBarCount: UInt8 = 0
    package var battHistEnabled: UInt8 = 0
    package var battHistActive: UInt8 = 0
    package var battHistBolt: UInt8 = 0

    package var selectedHistoryBar: Int8 = -1
    package var panelKeyFocused: UInt8 = 0
    package var issueDismissable: UInt8 = 0
    package var initialVisible: UInt8 = 1
    package var pad1: UInt8 = 0
    package var pad2: UInt8 = 0

    package init() {}
}

/// Structural key for control-facing state; changes bump `controlEpoch` so stale edits
/// from a prior connection, preset (including same-preset re-picks), Quick Listen state,
/// notification, or panel session are rejected cleanly.
/// Battery-only ticks are intentionally excluded so EQ/ambient drags stay uninterrupted.
private struct ControlEpochKey: Equatable {
    let connection: HeadsetModel.Connection
    let profileID: String
    let deviceAddress: String?
    let noise: NoiseControl?
    let equalizer: EqualizerSetting?
    let presetSelections: Int
    let presetCodes: [UInt8]
    let bandFrequencies: [Int]?
    let dsee: Bool?
    let quickSource: SceneController.HoldSource?
    let busy: Bool
    let locked: Bool
    let panelEditRevision: UInt64
}

/// Thin Swift OS-services host owned by Variant B (`Blood/MuffleUI` via `libMuffleHost.dylib`).
/// Delegates 100% of Bluetooth safety to Stage 2 `HeadsetModel` and 100% of persistence/metrics
/// to Stage 3 `ListeningMetrics`/`SceneController`, while exposing zero-polling pipe wakeups
/// and straight-RGBA 3D SceneKit frames to Blood's native Metal UI.
@MainActor
package final class MuffleHostEngine: NSObject {
    private let sample: Bool
    private let model: HeadsetModel
    private let controls: SceneController
    private let loginItem: LoginItem
    private let updates: UpdateController?
    private let watcher: BluetoothWatcher?
    private let renderer3D = OffscreenHeadphoneRenderer()
    private var statusItem: NSStatusItem?
    private weak var panelWindow: NSWindow?
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var pendingWindowRequest: UInt8 = 0 // 0=none, 1=toggle, 2=showIfHidden
    private var stateRevision: UInt32 = 1
    private var controlEpoch: UInt32 = 1
    private var issueGenerationCounter: UInt32 = 0
    private var activeIssueGeneration: UInt32 = 0
    private var lastObservedIssueToken: SceneController.IssueToken?
    private var lastControlKey: ControlEpochKey?
    private var selectedPeriod: HistoryPeriod = .week
    private var selectedHistoryBar: Int? = nil
    private var lastObservedHistoryDeviceID: String? = nil
    private var cachedHistorySummary: HistorySummary?
    private var cachedHistoryPresentation: HistoryViewPresentation?
    private var cachedPresets: [EqualizerPreset] = []
    private var cachedPinnedScenes: [ListeningScene] = []
    private var cachedAllScenes: [ListeningScene] = []
    private var activeTheme: PanelTheme
    private let initialPanelVisible: Bool
    private var launchResolutionCompleted: Bool
    private var panelVisible = true
    private var panelKeyFocused = true
    private var appActive = true
    private var didAnchorPanelInitially = false
    private var pendingAnchorToStatusItem = false
    private var sleeping = false
    private var screenLocked = false
    private var inactiveSession = false
    private var terminating = false
    private var isStopped = false
    private let workspaceRelay: OrderedNotificationRelay<Notification.Name>
    private var workspaceObserversActive = false
    private var reopenHandlerActive = false
    private var activeNoticeDevice: String?
    private var noticeTask: Task<Void, Never>?
    private var noticeTaskDevice: String?
    private var loginFallbackTask: Task<Void, Never>?
    private var last3DTapUptime: TimeInterval = -10.0
    package private(set) var resetPoseCountForTesting = 0
    package private(set) var reopenRefreshCountForTesting = 0
    package private(set) var panelOrderFrontCountForTesting = 0
    package private(set) var statusIconSymbolForTesting = ""
    package private(set) var statusIconLabelForTesting = ""
    package var isPanelKeyFocusedForTesting: Bool { panelKeyFocused }
    package var isDragging3DForTesting: Bool { renderer3D.isDragging }
    package var orientation3DForTesting: simd_quatf { renderer3D.currentOrientationForTesting }
    private let reduceMotionProvider: () -> Bool
    private let uptimeProvider: () -> TimeInterval
    private let screenVisibleFrameProvider: (NSWindow?) -> NSRect?
    private let statusItemVisibleProvider: (() -> Bool)?
    private let statusItemPlacementProvider: (() -> (frame: NSRect, visibleFrame: NSRect)?)?
    private let loginFallbackChecks: Int
    private let loginFallbackInterval: Duration
    private let noticeSettleDuration: Duration
    private let noticeDisplayDuration: Duration
    private let holdDrainTimeout: TimeInterval

    package var wakeFD: Int32 { wakeReadFD }
    package var currentControlEpoch: UInt32 { controlEpoch }
    package var currentIssueGeneration: UInt32 { activeIssueGeneration }
    package var isCalibrationNoticeShowing: Bool {
        activeNoticeDevice != nil && activeNoticeDevice == controls.calibrationNoticeDevice
    }

    nonisolated package static func makeWakePipe() -> (readFD: Int32, writeFD: Int32)? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds {
            let flags = fcntl(fd, F_GETFL)
            guard flags != -1,
                  fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
                close(fds[0])
                close(fds[1])
                return nil
            }
        }
        return (fds[0], fds[1])
    }

    package convenience init?(mode: UInt8, variant: String) {
        self.init(mode: mode, variant: variant, begin: { Startup.begin() }, offerMove: {
            // No model exists yet. Returning nil exits the live Blood process after relaunch is scheduled.
            AppMover.offerIfNeeded(quit: {})
        })
    }

    convenience init?(mode: UInt8, variant: String, begin: () -> Bool, offerMove: () -> Bool) {
        let isSample = (mode != 0)
        if !isSample {
            // Live mode: explicitly initialize NSApplication.shared before Startup.begin()
            // can present modal recovery alerts, and enforce single-instance lock + recovery (A-S5-37).
            _ = NSApplication.shared
            // Match the normal startup order. Never replace a running copy or skip recovery.
            guard begin(), !offerMove() else { return nil }
            let liveModel = HeadsetModel()
            let liveControls = SceneController(model: liveModel, sample: false)
            let liveLogin = LoginItem()
            let liveUpdates = UpdateController()
            let liveWatcher = BluetoothWatcher()
            let theme = PanelTheme.selected(UserDefaults.standard.string(forKey: PanelTheme.storageKey))
            self.init(
                sample: false,
                model: liveModel,
                controls: liveControls,
                loginItem: liveLogin,
                updates: liveUpdates,
                watcher: liveWatcher,
                initialTheme: theme,
                autoConnect: true,
                installStatusItem: true,
                observeSystemEvents: true,
                launchedAtLogin: nil
            )
        } else {
            let sampleHeadset = SampleHeadset(variant: variant)
            let sampleModel = HeadsetModel(opener: {
                if variant == "disconnected" { throw HeadsetError.openFailed(0) }
                if variant == "unsupported" { throw HeadsetError.notSupported("WH-1000XM4") }
                return sampleHeadset
            })
            let sampleControls = SceneController(model: sampleModel, sample: true)
            self.init(
                sample: true,
                model: sampleModel,
                controls: sampleControls,
                loginItem: .offline(),
                updates: nil,
                watcher: nil,
                initialTheme: PanelTheme.snapshotSelection,
                autoConnect: true,
                installStatusItem: false,
                observeSystemEvents: true
            )
        }
    }

    /// Injectable initializer for unit and lifecycle verification without touching global locks or Bluetooth.
    init?(
        sample: Bool,
        model: HeadsetModel,
        controls: SceneController,
        loginItem: LoginItem = .offline(),
        updates: UpdateController? = nil,
        watcher: BluetoothWatcher? = nil,
        initialTheme: PanelTheme = .crema,
        autoConnect: Bool = false,
        installStatusItem: Bool = false,
        observeSystemEvents: Bool = false,
        launchedAtLogin: Bool? = false,
        statusItemVisibleProvider: (() -> Bool)? = nil,
        statusItemPlacementProvider: (() -> (frame: NSRect, visibleFrame: NSRect)?)? = nil,
        loginFallbackChecks: Int = 15,
        loginFallbackInterval: Duration = .milliseconds(100),
        wakePipeFactory: () -> (readFD: Int32, writeFD: Int32)? = MuffleHostEngine.makeWakePipe,
        reduceMotionProvider: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        screenVisibleFrameProvider: @escaping (NSWindow?) -> NSRect? = { ($0?.screen ?? NSScreen.main)?.visibleFrame },
        noticeSettleDuration: Duration = .milliseconds(350),
        noticeDisplayDuration: Duration = .seconds(6),
        holdDrainTimeout: TimeInterval = 3.0,
        workspaceScheduler: @escaping OrderedNotificationRelay<Notification.Name>.MainScheduler = OrderedNotificationRelay<Notification.Name>.defaultScheduleOffMain
    ) {
        guard let fds = wakePipeFactory() else { return nil }
        self.sample = sample
        self.model = model
        self.controls = controls
        self.loginItem = loginItem
        self.updates = updates
        self.watcher = watcher
        self.activeTheme = initialTheme
        self.wakeReadFD = fds.readFD
        self.wakeWriteFD = fds.writeFD
        self.reduceMotionProvider = reduceMotionProvider
        self.uptimeProvider = uptimeProvider
        self.screenVisibleFrameProvider = screenVisibleFrameProvider
        self.statusItemVisibleProvider = statusItemVisibleProvider
        self.statusItemPlacementProvider = statusItemPlacementProvider
        self.loginFallbackChecks = loginFallbackChecks
        self.loginFallbackInterval = loginFallbackInterval
        self.noticeSettleDuration = noticeSettleDuration
        self.noticeDisplayDuration = noticeDisplayDuration
        self.holdDrainTimeout = holdDrainTimeout
        self.workspaceRelay = OrderedNotificationRelay(scheduleOffMain: workspaceScheduler)

        // Match Variant A's quiet login launch (A-S5-44): sample/manual launches start visible;
        // explicit login launches or deferred live launches waiting for finishLaunching start hidden
        // so BloodUI never flashes or activates before the launch AppleEvent is inspected.
        let resolvedStartVisible: Bool
        let resolvedNow: Bool
        let startLoginFallback: Bool
        if sample {
            resolvedStartVisible = true
            resolvedNow = true
            startLoginFallback = false
        } else if let explicitLogin = launchedAtLogin {
            resolvedStartVisible = !explicitLogin
            resolvedNow = true
            startLoginFallback = explicitLogin
        } else if NSApp?.isRunning == true {
            let atLogin = LaunchBehavior.isLaunchedAtLogin()
            resolvedStartVisible = !atLogin
            resolvedNow = true
            startLoginFallback = atLogin
        } else {
            resolvedStartVisible = false
            resolvedNow = false
            startLoginFallback = false
        }
        self.initialPanelVisible = resolvedStartVisible
        self.launchResolutionCompleted = resolvedNow
        self.panelVisible = resolvedStartVisible
        self.panelKeyFocused = resolvedStartVisible
        self.appActive = resolvedStartVisible

        super.init()
        self.workspaceRelay.attachHandler { [weak self] name in
            guard let self, !self.isStopped else { return }
            self.handleWorkspaceEvent(name)
        }
        renderer3D.reduceMotionProvider = reduceMotionProvider

        controls.panel.presented = resolvedStartVisible
        controls.panel.update(visible: resolvedStartVisible, key: resolvedStartVisible, appActive: resolvedStartVisible)
        controls.panel.headerVisible = true
        controls.start()

        if observeSystemEvents {
            observeWorkspaceAndFocus()
        }

        if !sample {
            if installStatusItem {
                setupStatusItem()
            }
            if startLoginFallback {
                startLoginHiddenFallback()
            }
            watcher?.start(
                onConnect: { [weak self] in self?.model.connect(background: true) },
                onFallback: { [weak self] in self?.model.retryInBackground() }
            )
            if autoConnect {
                model.connect()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    self?.updates?.startIfNeeded()
                }
            }
        } else if autoConnect {
            model.connect()
            let deadline = ContinuousClock.now + .seconds(3)
            while model.connection == .connecting, ContinuousClock.now < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }

        refreshControlEpoch()
        updateStatusIcon()
        startObservation()
        scheduleCalibrationNoticeIfNeeded()
        signalWake()
    }

    package func destroy() {
        guard !isStopped else { return }
        terminating = true
        controls.setLocked(true)
        noticeTask?.cancel()
        noticeTask = nil
        activeNoticeDevice = nil
        noticeTaskDevice = nil
        loginFallbackTask?.cancel()
        loginFallbackTask = nil

        // Drain any active Quick Listen hold before stopping controllers or disconnecting,
        // matching Variant A's applicationShouldTerminate contract.
        if controls.quickSource != nil {
            var finished = false
            Task { @MainActor [controls] in
                _ = await controls.finishHold()
                finished = true
            }
            let deadline = Date().addingTimeInterval(max(0.1, holdDrainTimeout))
            while !finished, controls.quickSource != nil, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        }

        isStopped = true
        watcher?.stop()
        removeWorkspaceAndFocusObservers()
        controls.stop()
        model.disconnect()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        if wakeReadFD >= 0 { close(wakeReadFD); wakeReadFD = -1 }
        if wakeWriteFD >= 0 { close(wakeWriteFD); wakeWriteFD = -1 }
    }

    /// Cooperative async teardown for Swift callers and tests running on MainActor.
    package func destroyAsync() async {
        guard !isStopped else { return }
        terminating = true
        controls.setLocked(true)
        noticeTask?.cancel()
        noticeTask = nil
        activeNoticeDevice = nil
        noticeTaskDevice = nil
        loginFallbackTask?.cancel()
        loginFallbackTask = nil
        if controls.quickSource != nil {
            _ = await controls.finishHold()
        }
        isStopped = true
        watcher?.stop()
        removeWorkspaceAndFocusObservers()
        controls.stop()
        model.disconnect()
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        if wakeReadFD >= 0 { close(wakeReadFD); wakeReadFD = -1 }
        if wakeWriteFD >= 0 { close(wakeWriteFD); wakeWriteFD = -1 }
    }

    private func observeWorkspaceAndFocus() {
        guard !workspaceObserversActive else { return }
        workspaceObserversActive = true
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            workspace.addObserver(self, selector: #selector(workspaceNotification(_:)), name: name, object: nil)
        }
        // Observe Reduce Motion / accessibility display changes so Variant B stops or resumes animations live (A-S5-29).
        workspace.addObserver(
            self,
            selector: #selector(accessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(workspaceNotification(_:)), name: Notification.Name(name), object: nil
            )
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowResignedKey(_:)), name: NSWindow.didResignKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(windowResizedOrMoved(_:)), name: NSWindow.didResizeNotification, object: nil)
        center.addObserver(self, selector: #selector(windowResizedOrMoved(_:)), name: NSWindow.didChangeScreenNotification, object: nil)
        center.addObserver(self, selector: #selector(screenParametersChanged(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(appResignedActive(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appBecameActive(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(willFinishLaunching(_:)), name: NSApplication.willFinishLaunchingNotification, object: nil)
        center.addObserver(self, selector: #selector(defaultsChanged(_:)), name: UserDefaults.didChangeNotification, object: nil)
        if !sample {
            // Handle Finder/Spotlight/Launchpad reopen without replacing pkg/ui's NSApp.delegate (A-S5-23).
            NSAppleEventManager.shared().setEventHandler(
                self,
                andSelector: #selector(handleReopenAppleEvent(_:withReplyEvent:)),
                forEventClass: AEEventClass(kCoreEventClass),
                andEventID: AEEventID(kAEReopenApplication)
            )
            reopenHandlerActive = true
        }
    }

    private func removeWorkspaceAndFocusObservers() {
        guard workspaceObserversActive else { return }
        workspaceObserversActive = false
        if reopenHandlerActive {
            reopenHandlerActive = false
            NSAppleEventManager.shared().removeEventHandler(
                forEventClass: AEEventClass(kCoreEventClass),
                andEventID: AEEventID(kAEReopenApplication)
            )
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    /// Registers the active BloodUI panel window explicitly for deterministic lifecycle tests (A-S5-27, A-S5-30).
    package func registerPanelWindowForTesting(_ window: NSWindow) {
        panelWindow = window
    }

    private var expectedPanelTitle: String {
        sample ? "Muffle · Blood UI Demo" : "Muffle"
    }

    /// Identifies ONLY the actual BloodUI FloatingPanel (UiPanel : NSPanel), rejecting Settings,
    /// sheets attached to any window, Sparkle updater windows, and alerts (A-S5-27).
    private func isBloodPanelWindow(_ win: NSWindow) -> Bool {
        if let known = panelWindow {
            return win === known
        }
        guard !controls.isManageWindow(win),
              win.sheetParent == nil,
              !win.isSheet,
              win is NSPanel,
              NSStringFromClass(type(of: win)) == "UiPanel",
              win.title == expectedPanelTitle else {
            return false
        }
        panelWindow = win
        applyPanelCornerMask(to: win)
        return true
    }

    private func applyPanelCornerMask(to win: NSWindow) {
        var changed = false
        if win.isOpaque {
            win.isOpaque = false
            changed = true
        }
        if win.backgroundColor != .clear {
            win.backgroundColor = .clear
            changed = true
        }
        if !win.hasShadow {
            win.hasShadow = true
            changed = true
        }
        if let content = win.contentView {
            func roundView(_ view: NSView) {
                if !view.wantsLayer {
                    view.wantsLayer = true
                    changed = true
                }
                guard let layer = view.layer else { return }
                if layer.cornerRadius != 14 {
                    layer.cornerRadius = 14
                    changed = true
                }
                if layer.cornerCurve != .continuous {
                    layer.cornerCurve = .continuous
                    changed = true
                }
                if !layer.masksToBounds {
                    layer.masksToBounds = true
                    changed = true
                }
            }
            roundView(content)
            for subview in content.subviews {
                roundView(subview)
            }
        }
        if changed {
            win.invalidateShadow()
        }
    }

    private func resolvePanelWindow() -> NSWindow? {
        if let known = panelWindow { return known }
        // NSApp may be nil during early headless/snapshot pollState before pkg/ui initializes NSApplication.shared.
        guard let app = NSApp else { return nil }
        return app.windows.first(where: { isBloodPanelWindow($0) })
    }

    private func currentMaxPanelHeight() -> UInt32 {
        let win = resolvePanelWindow()
        guard let vis = screenVisibleFrameProvider(win), vis.height.isFinite, vis.height > 0 else {
            return 0
        }
        // Match Variant A PanelSize.updateHeight margin so expanded BloodUI content never exceeds screen height (A-S5-30).
        let available = max(240.0, floor(vis.height - 44.0))
        return UInt32(clamping: Int(available))
    }

    /// Keeps the BloodUI panel strictly inside the current display's usable frame when expanding or reopening (A-S5-30).
    @discardableResult
    package func clampPanelFrameToVisibleScreen() -> Bool {
        guard let win = resolvePanelWindow(),
              let vis = screenVisibleFrameProvider(win),
              vis.width.isFinite, vis.height.isFinite else {
            return false
        }
        let margin: CGFloat = 8
        let usable = vis.insetBy(dx: margin, dy: margin)
        guard usable.width >= 100, usable.height >= 120 else { return false }
        let frame = win.frame
        let clampedW = min(frame.width, usable.width)
        let clampedH = min(frame.height, usable.height)
        var x = frame.origin.x
        var y = frame.origin.y
        if x < usable.minX { x = usable.minX }
        if x + clampedW > usable.maxX { x = usable.maxX - clampedW }
        if y < usable.minY { y = usable.minY }
        if y + clampedH > usable.maxY { y = usable.maxY - clampedH }
        let next = NSRect(x: x.rounded(), y: y.rounded(), width: clampedW, height: clampedH)
        guard abs(next.origin.x - frame.origin.x) > 0.5
            || abs(next.origin.y - frame.origin.y) > 0.5
            || abs(next.size.width - frame.size.width) > 0.5
            || abs(next.size.height - frame.size.height) > 0.5 else {
            return false
        }
        win.setFrame(next, display: true)
        return true
    }

    /// Anchors the live BloodUI panel beneath the menu bar icon (or top-right fallback if hidden
    /// under the notch), matching Variant A's placement in MuffleApp.positionWindow.
    @discardableResult
    package func anchorPanelUnderStatusItemIfNeeded(force: Bool = false) -> Bool {
        guard !sample, let win = resolvePanelWindow() else { return false }
        applyPanelCornerMask(to: win)
        guard force || !didAnchorPanelInitially || pendingAnchorToStatusItem else { return false }
        let width = max(win.frame.width, 398)
        let margin: CGFloat = 12
        let placement: (frame: NSRect, visibleFrame: NSRect)? = if let provider = statusItemPlacementProvider {
            provider()
        } else {
            LaunchBehavior.statusItemOnScreen(statusItem).map { ($0.frame, $0.screen.visibleFrame) }
        }
        let targetTopLeft: NSPoint?
        if let (iconFrame, area) = placement, area.width.isFinite, area.height.isFinite, area.width > 0 {
            let idealX = iconFrame.midX - width / 2
            let x = min(max(idealX, area.minX + margin), area.maxX - width - margin)
            targetTopLeft = NSPoint(x: x.rounded(), y: (area.maxY - 8).rounded())
        } else if let area = screenVisibleFrameProvider(win), area.width.isFinite, area.height.isFinite, area.width > 0 {
            let x = max(area.minX + margin, area.maxX - width - margin)
            targetTopLeft = NSPoint(x: x.rounded(), y: (area.maxY - 8).rounded())
        } else {
            targetTopLeft = nil
        }
        didAnchorPanelInitially = true
        pendingAnchorToStatusItem = false
        guard let target = targetTopLeft else { return false }
        let currentTopLeft = NSPoint(x: win.frame.minX, y: win.frame.maxY)
        if abs(currentTopLeft.x - target.x) > 0.5 || abs(currentTopLeft.y - target.y) > 0.5 {
            win.setFrameTopLeftPoint(target)
        }
        _ = clampPanelFrameToVisibleScreen()
        return true
    }

    private func bringPanelToFrontIfPresent() {
        guard let win = resolvePanelWindow() else { return }
        if !anchorPanelUnderStatusItemIfNeeded() {
            clampPanelFrameToVisibleScreen()
        }
        win.makeKeyAndOrderFront(nil)
        panelOrderFrontCountForTesting += 1
    }

    @objc private func willFinishLaunching(_ note: Notification) {
        handleWillFinishLaunching(launchedAtLogin: LaunchBehavior.isLaunchedAtLogin())
    }

    /// Resolves deferred live launch visibility while the initial kAEOpenApplication AppleEvent is
    /// current inside NSApplication.finishLaunching, sharing Variant A's quiet login launch and
    /// hidden-status-item fallback without replacing pkg/ui's NSApp.delegate (A-S5-44).
    package func handleWillFinishLaunching(launchedAtLogin: Bool) {
        guard !sample, !isStopped, !launchResolutionCompleted else { return }
        launchResolutionCompleted = true
        if !launchedAtLogin {
            if !panelVisible {
                pendingWindowRequest = 2
                signalWake()
            }
        } else {
            startLoginHiddenFallback()
        }
    }

    private func isStatusItemVisibleForFallback() -> Bool {
        if let provider = statusItemVisibleProvider {
            return provider()
        }
        return LaunchBehavior.statusItemIsVisible(statusItem)
    }

    private func startLoginHiddenFallback() {
        loginFallbackTask?.cancel()
        loginFallbackTask = LaunchBehavior.startHiddenStatusItemFallback(
            checks: loginFallbackChecks,
            interval: loginFallbackInterval,
            isVisible: { [weak self] in
                guard let self, !self.isStopped else { return true }
                return self.isStatusItemVisibleForFallback()
            },
            onStillHidden: { [weak self] in
                guard let self, !self.isStopped, !self.panelVisible else { return }
                self.pendingWindowRequest = 2
                self.signalWake()
            }
        )
    }

    @objc private func handleReopenAppleEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        handleApplicationReopen()
    }

    /// Re-presents the panel on Finder/Spotlight/Launchpad reopen without toggling an already visible panel hidden (A-S5-23, A-S5-27).
    package func handleApplicationReopen() {
        guard !isStopped else { return }
        pendingWindowRequest = 2
        if !sample, let app = NSApp, !app.isActive {
            app.activate(ignoringOtherApps: true)
        }
        if panelVisible {
            bringPanelToFrontIfPresent()
            refreshOnReopen()
        }
        signalWake()
    }

    private func refreshOnReopen() {
        reopenRefreshCountForTesting += 1
        controls.metrics.refreshDisplayState()
        model.refresh()
        loginItem.reload()
    }

    nonisolated private func runOnMainActor(_ work: @escaping @MainActor (MuffleHostEngine) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work(self) }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    work(self)
                }
            }
        }
    }

    @objc nonisolated private func accessibilityDisplayOptionsChanged(_ note: Notification) {
        runOnMainActor { $0.handleAccessibilityDisplayOptionsChange() }
    }

    package func handleAccessibilityDisplayOptionsChange() {
        guard !isStopped else { return }
        signalWake()
    }

    @objc private func windowResizedOrMoved(_ note: Notification) {
        guard !isStopped, let win = note.object as? NSWindow, isBloodPanelWindow(win) else { return }
        _ = clampPanelFrameToVisibleScreen()
        signalWake()
    }

    @objc private func screenParametersChanged(_ note: Notification) {
        guard !isStopped else { return }
        _ = clampPanelFrameToVisibleScreen()
        signalWake()
    }

    private func cancel3DDragIfHeroUnavailable() {
        if renderer3D.isDragging && (!model.isConnected || !panelVisible || !panelKeyFocused || !appActive || controls.locked) {
            renderer3D.endDrag()
        }
    }

    @objc nonisolated package func workspaceNotification(_ note: Notification) {
        workspaceRelay.enqueue(note.name)
    }

    package func handleWorkspaceEvent(_ name: Notification.Name) {
        switch name {
        case NSWorkspace.willSleepNotification: sleeping = true
        case NSWorkspace.didWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification: inactiveSession = true
        case NSWorkspace.sessionDidBecomeActiveNotification: inactiveSession = false
        case Notification.Name("com.apple.screenIsLocked"): screenLocked = true
        case Notification.Name("com.apple.screenIsUnlocked"): screenLocked = false
        default: return
        }
        controls.setLocked(sleeping || screenLocked || inactiveSession || terminating)
        cancel3DDragIfHeroUnavailable()
        refreshControlEpoch()
        scheduleCalibrationNoticeIfNeeded()
        signalWake()
    }

    @objc private func windowResignedKey(_ note: Notification) {
        guard let win = note.object as? NSWindow else { return }
        handleWindowResignedKey(win)
    }

    @objc private func windowBecameKey(_ note: Notification) {
        guard let win = note.object as? NSWindow else { return }
        handleWindowBecameKey(win)
    }

    package func handleWindowResignedKey(_ win: NSWindow) {
        guard isBloodPanelWindow(win) else { return }
        handleWindowKeyChange(isKey: false)
    }

    /// Tracks ONLY the actual BloodUI panel as key; Settings, sheets, and updater windows revoke panel focus (A-S5-27).
    package func handleWindowBecameKey(_ win: NSWindow) {
        if isBloodPanelWindow(win) {
            _ = anchorPanelUnderStatusItemIfNeeded()
            handleWindowKeyChange(isKey: true)
        } else {
            handleWindowKeyChange(isKey: false)
        }
    }

    package func handleWindowKeyChange(isKey: Bool) {
        panelKeyFocused = isKey
        controls.panel.update(visible: panelVisible, key: isKey, appActive: appActive)
        if !isKey {
            if controls.quickSource == .panel { controls.release() }
            controls.panel.invalidateEdits()
        }
        cancel3DDragIfHeroUnavailable()
        refreshControlEpoch()
        scheduleCalibrationNoticeIfNeeded()
        signalWake()
    }

    @objc private func appResignedActive(_ note: Notification) {
        handleAppActiveChange(active: false)
    }

    @objc private func appBecameActive(_ note: Notification) {
        handleAppActiveChange(active: true)
    }

    package func handleAppActiveChange(active: Bool) {
        appActive = active
        controls.panel.update(visible: panelVisible, key: panelKeyFocused, appActive: active)
        if !active {
            if controls.quickSource == .panel { controls.release() }
            controls.panel.invalidateEdits()
        }
        cancel3DDragIfHeroUnavailable()
        refreshControlEpoch()
        scheduleCalibrationNoticeIfNeeded()
        signalWake()
    }

    @objc nonisolated private func defaultsChanged(_ note: Notification) {
        runOnMainActor { $0.handleDefaultsChanged() }
    }

    private func handleDefaultsChanged() {
        guard !sample, !isStopped else { return }
        let stored = PanelTheme.selected(UserDefaults.standard.string(forKey: PanelTheme.storageKey))
        if stored != activeTheme {
            activeTheme = stored
            signalWake()
        }
    }

    private func nextIssueGeneration() -> UInt32 {
        issueGenerationCounter &+= 1
        if issueGenerationCounter == 0 { issueGenerationCounter = 1 }
        return issueGenerationCounter
    }

    private func refreshIssueGeneration() {
        let current = controls.displayedIssue?.token
        if current != lastObservedIssueToken {
            lastObservedIssueToken = current
            if current != nil {
                activeIssueGeneration = nextIssueGeneration()
            } else {
                activeIssueGeneration = 0
            }
        }
    }

    private func refreshControlEpoch() {
        cancel3DDragIfHeroUnavailable()
        refreshIssueGeneration()
        let current = ControlEpochKey(
            connection: model.connection,
            profileID: model.profile.id,
            deviceAddress: model.deviceAddress,
            noise: model.liveNoise,
            equalizer: model.liveEqualizer,
            presetSelections: model.presetSelections,
            presetCodes: EqualizerInput(controls)?.presets.map(\.code) ?? [],
            bandFrequencies: model.liveBandFrequencies,
            dsee: model.liveDSEE,
            quickSource: controls.quickSource,
            busy: controls.busy,
            locked: controls.locked,
            panelEditRevision: controls.panel.revision
        )
        if let last = lastControlKey {
            if last != current {
                controlEpoch &+= 1
                if controlEpoch == 0 { controlEpoch = 1 }
                lastControlKey = current
            }
        } else {
            lastControlKey = current
        }
    }

    private func scheduleCalibrationNoticeIfNeeded() {
        guard !isStopped else { return }
        let noticeDevice = controls.calibrationNoticeDevice
        if noticeDevice == nil {
            if noticeTask != nil || activeNoticeDevice != nil {
                noticeTask?.cancel()
                noticeTask = nil
                noticeTaskDevice = nil
                activeNoticeDevice = nil
                signalWake()
            }
            return
        }
        guard let deviceID = noticeDevice else { return }
        if activeNoticeDevice == deviceID || noticeTaskDevice == deviceID {
            return
        }
        if controls.metrics.devices.first(where: { $0.id == deviceID })?.calibrationNoticeShown == true {
            return
        }
        noticeTask?.cancel()
        noticeTaskDevice = deviceID
        let settle = noticeSettleDuration
        let display = noticeDisplayDuration
        noticeTask = Task { @MainActor [weak self] in
            if settle > .zero {
                try? await Task.sleep(for: settle)
            }
            guard let self, !Task.isCancelled, !self.isStopped,
                  self.controls.calibrationNoticeDevice == deviceID,
                  self.controls.metrics.claimCalibrationNotice(for: deviceID) else {
                if let self, self.noticeTaskDevice == deviceID {
                    self.noticeTaskDevice = nil
                }
                return
            }
            self.activeNoticeDevice = deviceID
            AccessibilityNotification.Announcement("Battery calibration complete").post()
            self.signalWake()
            if display > .zero {
                try? await Task.sleep(for: display)
            }
            guard !self.isStopped else { return }
            if self.activeNoticeDevice == deviceID {
                self.activeNoticeDevice = nil
                self.noticeTaskDevice = nil
                self.signalWake()
            }
        }
    }

    private func signalWake() {
        stateRevision &+= 1
        if stateRevision == 0 { stateRevision = 1 }
        guard wakeWriteFD >= 0 else { return }
        var b: UInt8 = 1
        _ = Darwin.write(wakeWriteFD, &b, 1)
    }

    package func drainWake() {
        guard wakeReadFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 64)
        while Darwin.read(wakeReadFD, &buf, buf.count) > 0 {}
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusClick)
        }
        statusItem = item
        updateStatusIcon()
    }

    @objc package func handleStatusClick() {
        if !panelVisible {
            pendingAnchorToStatusItem = true
        }
        pendingWindowRequest = 1
        signalWake()
    }

    private func updateStatusIcon() {
        let connected = model.isConnected
        let label = connected ? "Muffle, connected" : "Muffle, not connected"
        let attention = !controls.locked && controls.issue != nil && !controls.overlay
        let symbol = attention ? "exclamationmark.triangle" : Symbols.headphones(connected: connected)
        let accessibilityLabel = attention ? "Muffle needs attention" : label
        statusIconSymbolForTesting = symbol
        statusIconLabelForTesting = accessibilityLabel
        guard let button = statusItem?.button else { return }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.setAccessibilityLabel(accessibilityLabel)
    }

    private func startObservation() {
        guard !isStopped else { return }
        withObservationTracking {
            _ = model.connection
            _ = model.state
            _ = model.profile.id
            _ = model.deviceAddress
            _ = model.message
            _ = model.actionBusy
            _ = model.presetSelections
            _ = controls.selected
            _ = controls.busy
            _ = controls.quickSource
            _ = controls.issue
            _ = controls.locked
            _ = controls.overlay
            _ = controls.sampleTheme
            _ = controls.panel.revision
            _ = controls.calibrationNoticeDevice
            _ = controls.library.scenes
            _ = controls.library.storageError
            _ = controls.metrics.dataRevision
            _ = controls.metrics.selectedDeviceID
            _ = controls.metrics.lastBatteryEvaluation
            _ = controls.metrics.storageError
            _ = loginItem.error
            _ = updates?.updateAvailable
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isStopped else { return }
                if self.sample && self.controls.sampleTheme != self.activeTheme {
                    self.activeTheme = self.controls.sampleTheme
                }
                self.refreshControlEpoch()
                self.scheduleCalibrationNoticeIfNeeded()
                self.updateStatusIcon()
                self.signalWake()
                self.startObservation()
            }
        }
    }

    // MARK: - Polling State Snapshot

    package func pollState(
        header: UnsafeMutablePointer<MuffleHostHeaderC>,
        expectedSize: UInt64,
        eqBands: UnsafeMutablePointer<Int32>?, eqBandsLen: Int,
        eqFreqs: UnsafeMutablePointer<Int32>?, eqFreqsLen: Int,
        eqPresets: UnsafeMutablePointer<UInt8>?, eqPresetsLen: Int,
        historyBars: UnsafeMutablePointer<Double>?, historyBarsLen: Int
    ) -> UInt8 {
        guard expectedSize == UInt64(MemoryLayout<MuffleHostHeaderC>.size) else { return 0 }
        // Reject negative slice lengths cleanly instead of trapping.
        if eqBandsLen < 0 || eqFreqsLen < 0 || eqPresetsLen < 0 || historyBarsLen < 0 { return 0 }

        // Pump any pending MainActor work so Swift observations reflect immediately.
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
        refreshControlEpoch()
        scheduleCalibrationNoticeIfNeeded()

        var h = MuffleHostHeaderC()
        h.stateRevision = stateRevision
        h.controlEpoch = controlEpoch
        h.connectionState = switch model.connection {
        case .idle: 0
        case .connecting: 1
        case .connected: 2
        case .unavailable: 3
        case .notSupported: 4
        }
        let hw = SonyHardwareModel(modelName: model.profile.id)
        h.hardwareCode = switch hw {
        case .wh1000xm6: 0
        case .wh1000xm5: 1
        case .wf1000xm5: 2
        case .ultWear: 3
        }
        h.supported = controls.supported ? 1 : 0
        h.untested = (model.profile.status == .untested) ? 1 : 0
        h.themeCode = switch activeTheme {
        case .crema: 0
        case .cremaDark: 1
        case .bloodMoon: 2
        }
        h.reducedMotion = reduceMotionProvider() ? 1 : 0
        h.toggleRequested = pendingWindowRequest
        pendingWindowRequest = 0
        h.updateAvailable = (updates?.updateAvailable == true) ? 1 : 0
        h.panelMaxHeight = currentMaxPanelHeight()
        if panelVisible {
            _ = anchorPanelUnderStatusItemIfNeeded()
        }

        if let batt = model.liveBattery {
            h.hasBattery = 1
            h.batteryPercent = UInt8(clamping: batt.percent)
            h.batteryCharging = batt.charging ? 1 : 0
        }
        if let earbuds = model.liveEarbuds {
            h.hasEarbuds = 1
            h.earbudLeftPct = earbuds.left.map { Int8(clamping: $0.percent) } ?? -1
            h.earbudLeftCharging = (earbuds.left?.charging == true) ? 1 : 0
            h.earbudRightPct = earbuds.right.map { Int8(clamping: $0.percent) } ?? -1
            h.earbudRightCharging = (earbuds.right?.charging == true) ? 1 : 0
            h.earbudCasePct = earbuds.chargingCase.map { Int8(clamping: $0.percent) } ?? -1
            h.earbudCaseCharging = (earbuds.chargingCase?.charging == true) ? 1 : 0
        }

        if let eval = controls.connectedBattery {
            switch eval.phase {
            case nil:
                h.calPhaseKind = 0
            case .calibrating(let c, let ch):
                h.calPhaseKind = 1
                h.calCompletedChecks = Int32(clamping: c)
                h.calChecking = ch ? 1 : 0
            case .rechecking(_, let ch):
                h.calPhaseKind = 2
                h.calChecking = ch ? 1 : 0
            case .complete:
                h.calPhaseKind = 3
                h.calCompletedChecks = 5
            }
            h.calHasRange = (eval.rangeHours != nil) ? 1 : 0
            switch eval.suppressionReason {
            case nil: h.calSuppressionKind = 0
            case .optedOut: h.calSuppressionKind = 1
            case .paused: h.calSuppressionKind = 2
            case .disconnected: h.calSuppressionKind = 3
            case .waitingForReading: h.calSuppressionKind = 4
            case .staleReading: h.calSuppressionKind = 5
            case .charging: h.calSuppressionKind = 6
            case .lowBattery: h.calSuppressionKind = 7
            case .learning(let done, let total):
                h.calSuppressionKind = 8
                h.calLearningDone = Int32(clamping: done)
                h.calLearningTotal = Int32(clamping: total)
            case .nonPositiveRate: h.calSuppressionKind = 9
            case .highVariation: h.calSuppressionKind = 10
            case .excessiveUncertainty: h.calSuppressionKind = 11
            case .calibrationPending: h.calSuppressionKind = 12
            }
        }
        h.calNoticeActive = isCalibrationNoticeShowing ? 1 : 0

        if let noise = model.liveNoise {
            h.hasNoise = 1
            h.noiseMode = switch noise.mode {
            case .off: 0
            case .noiseCancelling: 1
            case .ambient: 2
            }
            h.ambientLevel = UInt8(clamping: noise.ambientLevel)
            h.focusOnVoice = noise.focusOnVoice ? 1 : 0
        }
        if model.profile.hasDSEE, let dsee = model.liveDSEE {
            h.hasDSEE = 1
            h.dseeEnabled = dsee ? 1 : 0
        }
        h.busy = controls.busy ? 1 : 0
        h.locked = controls.locked ? 1 : 0
        h.quickSource = switch controls.quickSource {
        case nil: 0
        case .panel: 1
        case .shortcut: 2
        case .timed: 3
        }
        h.hasIssue = (controls.issue != nil || controls.library.storageError != nil) ? 1 : 0
        h.issueDismissable = (controls.issue != nil) ? 1 : 0
        h.issueGeneration = (controls.issue != nil) ? activeIssueGeneration : 0
        h.hasModelMessage = (model.message != nil || loginItem.error != nil) ? 1 : 0

        if let eqInput = EqualizerInput(controls) {
            h.eqHasGraph = eqInput.hasGraph ? 1 : 0
            h.eqEditable = eqInput.editable ? 1 : 0
            h.eqBandCount = UInt8(min(10, eqInput.setting.bands.count))
            h.eqLimit = UInt8(clamping: eqInput.limit)
            h.eqPresetCode = eqInput.setting.preset
            h.eqHasClearBass = eqInput.layout.hasClearBass ? 1 : 0
            cachedPresets = eqInput.presets
            h.eqPresetCount = UInt8(min(32, cachedPresets.count))
            if let bp = eqBands, eqBandsLen > 0 {
                let n = min(eqBandsLen, eqInput.setting.bands.count)
                for i in 0..<n { bp[i] = Int32(clamping: eqInput.setting.bands[i]) }
            }
            if let fp = eqFreqs, eqFreqsLen > 0 {
                let freqs = model.liveBandFrequencies ?? []
                let n = min(eqFreqsLen, freqs.count)
                for i in 0..<n { fp[i] = Int32(clamping: freqs[i]) }
            }
            if let pp = eqPresets, eqPresetsLen > 0 {
                let n = min(eqPresetsLen, cachedPresets.count)
                for i in 0..<n { pp[i] = cachedPresets[i].code }
            }
        } else {
            cachedPresets = []
        }

        let pinned = controls.library.pinnedScenes
        cachedPinnedScenes = pinned
        let allScenes = controls.library.scenes
        cachedAllScenes = allScenes
        h.pinnedSceneCount = UInt8(min(3, pinned.count))
        h.allSceneTotal = UInt32(clamping: allScenes.count)
        let selID = controls.selected
        h.activeSceneIndex = -1
        for i in 0..<min(3, pinned.count) {
            if pinned[i].id == selID { h.activeSceneIndex = Int8(i) }
            let glyphCode: UInt8 = switch pinned[i].glyph {
            case .coding: 0
            case .music: 1
            case .walking: 2
            case .focus: 3
            case .gaming: 4
            case .night: 5
            }
            if i == 0 { h.pinnedSceneGlyph0 = glyphCode }
            else if i == 1 { h.pinnedSceneGlyph1 = glyphCode }
            else if i == 2 { h.pinnedSceneGlyph2 = glyphCode }
        }

        let currentHistoryDeviceID = controls.metrics.activeDevice?.id
        if currentHistoryDeviceID != lastObservedHistoryDeviceID {
            selectedHistoryBar = nil
            lastObservedHistoryDeviceID = currentHistoryDeviceID
        }
        let (summary, presentation) = HistoryViewPresentation.make(
            metrics: controls.metrics,
            period: selectedPeriod,
            selectedBarIndex: selectedHistoryBar,
            hoveredBarIndex: nil
        )
        if let sel = selectedHistoryBar, !summary.bars.indices.contains(sel) || summary.isEmpty {
            selectedHistoryBar = nil
        }
        cachedHistorySummary = summary
        cachedHistoryPresentation = presentation
        h.historySupported = controls.metrics.isHistorySupported ? 1 : 0
        h.historyPaused = presentation.paused ? 1 : 0
        h.historyEnabled = (controls.metrics.activeDevice?.historyEnabled != false) ? 1 : 0
        h.historyPeriod = switch selectedPeriod {
        case .day: 0
        case .week: 1
        case .month: 2
        }
        h.historyBarCount = UInt8(min(32, summary.bars.count))
        h.historyTotalSeconds = UInt32(clamping: Int(summary.totalSeconds.rounded()))
        h.historyDeviceCount = UInt32(clamping: presentation.devices.count)
        if let activeID = controls.metrics.activeDevice?.id,
           let idx = presentation.devices.firstIndex(where: { $0.id == activeID }) {
            h.historyDeviceIndex = UInt32(clamping: idx)
        }
        h.battHistEnabled = (controls.metrics.activeDevice?.batteryEnabled == true) ? 1 : 0
        h.battHistActive = presentation.batteryIsActive ? 1 : 0
        h.battHistBolt = presentation.batteryShowsBolt ? 1 : 0
        h.selectedHistoryBar = selectedHistoryBar.map { Int8(clamping: $0) } ?? -1
        h.panelKeyFocused = (panelKeyFocused && appActive) ? 1 : 0
        h.initialVisible = initialPanelVisible ? 1 : 0

        if let hb = historyBars, historyBarsLen > 0 {
            let n = min(historyBarsLen, summary.bars.count)
            for i in 0..<n { hb[i] = summary.bars[i].seconds }
        }

        header.pointee = h
        return 1
    }

    // MARK: - Text Slots

    package func readText(slot: UInt32, index: UInt32, into dst: UnsafeMutablePointer<UInt8>, len: Int) -> Int32 {
        guard len > 0 else { return 0 }
        let text: String
        switch slot {
        case 0:
            text = model.isConnected ? model.profile.id : "Muffle"
        case 1:
            text = [model.liveCodec?.name, model.liveFirmware].compactMap { $0 }.joined(separator: " · ")
        case 2:
            let code = model.liveEqualizer?.preset ?? 0
            text = cachedPresets.first(where: { $0.code == code })?.name ?? EqualizerPreset(code: code).name
        case 3:
            let i = Int(index)
            text = cachedPinnedScenes.indices.contains(i) ? cachedPinnedScenes[i].name : ""
        case 4:
            text = controls.issue ?? controls.library.storageError ?? ""
        case 5:
            if let m = model.message ?? loginItem.error {
                text = m
            } else {
                switch model.connection {
                case .notSupported(let name):
                    text = "\(name) isn't supported yet. \(HeadsetError.verifiedModelsMessage)"
                case .unavailable(let reason):
                    text = reason
                default:
                    text = ""
                }
            }
        case 6:
            text = controls.metrics.todayLabel
        case 7:
            text = controls.connectedBattery?.detail ?? controls.connectedBattery?.progressTitle ?? "Battery status"
        case 8:
            text = controls.connectedBattery?.progressExplanation ?? ""
        case 9:
            text = cachedHistoryPresentation?.caption ?? cachedHistorySummary?.rangeLabel ?? ""
        case 10:
            text = cachedHistoryPresentation?.primaryText ?? "0m"
        case 11:
            text = cachedHistoryPresentation?.statusMessage ?? ""
        case 12:
            text = cachedHistoryPresentation?.batteryValue ?? ""
        case 13:
            text = cachedHistoryPresentation?.batterySubtitle ?? ""
        case 14:
            let devices = cachedHistoryPresentation?.devices ?? []
            let i = Int(index)
            text = devices.indices.contains(i) ? devices[i].title : ""
        case 15:
            let bars = cachedHistorySummary?.bars ?? []
            let i = Int(index)
            text = bars.indices.contains(i) ? bars[i].tickLabel : ""
        case 16:
            let bars = cachedHistorySummary?.bars ?? []
            let i = Int(index)
            text = bars.indices.contains(i) ? bars[i].detailLabel : ""
        case 17:
            let i = Int(index)
            text = cachedPresets.indices.contains(i) ? cachedPresets[i].name : ""
        case 18:
            let i = Int(index)
            text = cachedPinnedScenes.indices.contains(i) ? cachedPinnedScenes[i].id.uuidString : ""
        case 19:
            let i = Int(index)
            text = cachedAllScenes.indices.contains(i) ? cachedAllScenes[i].name : ""
        case 20:
            let i = Int(index)
            text = cachedAllScenes.indices.contains(i) ? cachedAllScenes[i].id.uuidString : ""
        case 21:
            text = cachedHistoryPresentation?.chartAccessibilityLabel ?? ""
        case 22:
            text = cachedHistoryPresentation?.storageError ?? controls.metrics.storageError ?? ""
        default:
            text = ""
        }
        return Self.copyUTF8Safe(text, into: dst, maxLen: len)
    }

    package static func copyUTF8Safe(_ text: String, into dst: UnsafeMutablePointer<UInt8>, maxLen: Int) -> Int32 {
        guard maxLen > 0 else { return 0 }
        let utf8 = Array(text.utf8)
        var copyLen = min(utf8.count, maxLen)
        // Never slice inside a multi-byte UTF-8 scalar sequence (N-S5-05).
        if copyLen < utf8.count {
            while copyLen > 0 && (utf8[copyLen] & 0xC0) == 0x80 {
                copyLen -= 1
            }
        }
        if copyLen > 0 {
            _ = utf8.withUnsafeBytes { raw in
                memcpy(dst, raw.baseAddress!, copyLen)
            }
        }
        return Int32(copyLen)
    }

    // MARK: - 3D SceneKit Rendering

    package func render3D(
        hardwareCode: UInt8,
        noiseMode: UInt8,
        bloodMoon: UInt8,
        dt: Double,
        into dst: UnsafeMutablePointer<UInt8>,
        byteCount: Int
    ) -> UInt8 {
        let hw: SonyHardwareModel = switch hardwareCode {
        case 1: .wh1000xm5
        case 2: .wf1000xm5
        case 3: .ultWear
        default: .wh1000xm6
        }
        let mode: XM6Mode? = switch noiseMode {
        case 0: .off
        case 1: .cancel
        case 2: .ambient
        default: nil
        }
        renderer3D.configure(hardware: hw, noiseMode: mode, bloodMoon: bloodMoon != 0)
        return renderer3D.renderStraightRGBA(dt: dt, width: 264, height: 184, into: dst, byteCount: byteCount) ? 1 : 0
    }

    package func drag3D(phase: UInt8, dx: Float, dy: Float, shift: UInt8) {
        let safeDX = dx.isFinite ? dx : 0
        let safeDY = dy.isFinite ? dy : 0
        let shiftHeld = (shift != 0) || NSEvent.modifierFlags.contains(.shift)
        switch phase {
        case 0: renderer3D.beginDrag()
        case 1: renderer3D.drag(dx: safeDX, dy: safeDY, shift: shiftHeld)
        case 2: renderer3D.endDrag()
        case 3:
            renderer3D.resetPose()
            resetPoseCountForTesting += 1
        case 4:
            // Always balance beginDrag() before tap detection so a single stationary click resumes auto-spin (A-S5-10, N-S5-R3-01).
            renderer3D.endDrag()
            let now = uptimeProvider()
            if now - last3DTapUptime <= 0.35 {
                renderer3D.resetPose()
                resetPoseCountForTesting += 1
                last3DTapUptime = -10.0
                signalWake()
            } else {
                last3DTapUptime = now
            }
        default: break
        }
    }

    // MARK: - Actions (All routed through Stage 2/3 safety-verified controllers)

    package func connect() { model.connect(); signalWake() }

    private var canAcceptPanelHardwareEdit: Bool {
        panelVisible && panelKeyFocused && appActive && controls.canEditPanel
    }

    package func setNoise(
        modeCode: UInt8,
        level: Int32,
        voice: UInt8,
        inheritsLevel: UInt8,
        expectedEpoch: UInt32
    ) {
        refreshControlEpoch()
        guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit, var target = model.liveNoise else { return }
        let mode: NoiseMode
        switch modeCode {
        case 0: mode = .off
        case 1: mode = .noiseCancelling
        case 2: mode = .ambient
        default: return
        }
        switch inheritsLevel {
        case 0:
            // Explicit Ambient level edit (slider drag or focused arrow key): user explicitly selected this level.
            guard mode == .ambient else { return }
            target.mode = .ambient
            target.ambientLevel = max(1, min(20, Int(level)))
            target.focusOnVoice = (voice != 0)
            model.setNoise(target, inheritsLevel: false)
        case 1:
            // Mode switch from noise rail: inherit verified stored level and restore remembered Focus on Voice (A-S5-03).
            target.mode = mode
            if mode == .ambient {
                target.focusOnVoice = model.lastFocusOnVoice
            }
            model.setNoise(target, inheritsLevel: true)
        case 2:
            // Voice-only edit while in Ambient mode: preserve requested Voice bit while enforcing Stage 2
            // inherited-level verification (matching Variant A AmbientControls.swift:66-69, A-S5-20).
            guard mode == .ambient, target.mode == .ambient else { return }
            target.focusOnVoice = (voice != 0)
            model.setNoise(target, inheritsLevel: true)
        default:
            return
        }
        refreshControlEpoch()
        signalWake()
    }

    package func setEQCurve(bands: [Int], expectedEpoch: UInt32) {
        refreshControlEpoch()
        guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit,
              let eq = EqualizerInput(controls), eq.editable,
              bands.count == eq.layout.bandCount else { return }
        // Fail closed on any Blood clamp or changed-mask trap; never submit after FFI failure (A-S5-17).
        var clamped: [Int] = []
        clamped.reserveCapacity(bands.count)
        for g in bands {
            guard let c = BloodUIStateBridge.eqClampBandChecked(g, limit: eq.limit) else { return }
            clamped.append(c)
        }
        guard let mask = BloodUIStateBridge.eqChangedMaskChecked(previous: eq.setting.bands, current: clamped),
              mask != 0 else { return }
        model.setCurve(clamped)
        refreshControlEpoch()
        signalWake()
    }

    package func selectPreset(_ code: UInt8, expectedEpoch: UInt32) {
        refreshControlEpoch()
        guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit,
              let eq = EqualizerInput(controls),
              eq.presets.contains(where: { $0.code == code }) else { return }
        model.selectPreset(code)
        refreshControlEpoch()
        signalWake()
    }

    package func setDSEE(_ enabled: Bool, expectedEpoch: UInt32) {
        refreshControlEpoch()
        guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit, model.profile.hasDSEE else { return }
        model.setDSEE(enabled)
        refreshControlEpoch()
        signalWake()
    }

    package func applyScene(idString: String, expectedEpoch: UInt32) {
        refreshControlEpoch()
        guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit, let id = UUID(uuidString: idString) else { return }
        guard let scene = controls.library.scenes.first(where: { $0.id == id }) else { return }
        controls.apply(scene)
        refreshControlEpoch()
        signalWake()
    }

    package func quickListenAction(_ action: UInt8, expectedEpoch: UInt32) {
        refreshControlEpoch()
        switch action {
        case 0:
            // Panel hold start: bind to current control epoch and active focused panel session (A-S5-04).
            guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit else { return }
            controls.begin(.panel)
        case 1:
            // Timed 10s hold start: bind to current control epoch and active focused panel session (A-S5-04).
            guard expectedEpoch == controlEpoch, canAcceptPanelHardwareEdit else { return }
            controls.begin(.timed)
        case 2:
            // Panel hold release: release ONLY a hold owned by .panel (never cancel .shortcut or .timed, A-S5-04).
            guard controls.quickSource == .panel else { return }
            controls.release()
        case 3:
            // Timed hold stop: release ONLY a hold owned by .timed (never cancel .shortcut or .panel, A-S5-04).
            guard controls.quickSource == .timed else { return }
            controls.release()
        default:
            return
        }
        refreshControlEpoch()
        signalWake()
    }

    /// Binds issue dismissal strictly to the currently displayed controls.issue generation so duplicate or
    /// stale pre-sync dismissals can never acknowledge an underlying Quick Listen interruption (A-S5-25).
    package func dismissIssue(expectedGeneration: UInt32) {
        refreshIssueGeneration()
        guard let token = controls.displayedIssue?.token,
              expectedGeneration != 0,
              expectedGeneration == activeIssueGeneration else { return }
        guard controls.dismissIssue(expected: token) else { return }
        refreshIssueGeneration()
        signalWake()
    }

    package func toggleTheme(optionDown: UInt8) {
        let opt = (optionDown != 0) || NSEvent.modifierFlags.contains(.option)
        let next = activeTheme.switched(optionDown: opt)
        setTheme(next == .bloodMoon ? 2 : (next == .cremaDark ? 1 : 0))
    }

    package func setTheme(_ code: UInt8) {
        let next: PanelTheme = switch code {
        case 1: .cremaDark
        case 2: .bloodMoon
        default: .crema
        }
        activeTheme = next
        if !sample {
            UserDefaults.standard.set(next.rawValue, forKey: PanelTheme.storageKey)
        } else {
            controls.sampleTheme = next
        }
        signalWake()
    }

    package func setHistoryPeriod(_ code: UInt8) {
        let next: HistoryPeriod = switch code {
        case 0: .day
        case 2: .month
        default: .week
        }
        if next != selectedPeriod {
            selectedPeriod = next
            selectedHistoryBar = nil
        }
        signalWake()
    }

    package func selectHistoryBar(_ index: Int32) {
        if index < 0 {
            selectedHistoryBar = nil
        } else {
            let i = Int(index)
            if let summary = cachedHistorySummary, summary.bars.indices.contains(i), !summary.isEmpty {
                selectedHistoryBar = (selectedHistoryBar == i) ? nil : i
            } else {
                selectedHistoryBar = nil
            }
        }
        signalWake()
    }

    package func selectHistoryDevice(_ index: Int32) {
        let devices = cachedHistoryPresentation?.devices ?? []
        let i = Int(index)
        guard devices.indices.contains(i) else { return }
        controls.metrics.selectedDeviceID = devices[i].id
        selectedHistoryBar = nil
        signalWake()
    }

    package func openSettings() {
        controls.manage(nil, loginItem: loginItem, updates: updates)
    }

    package func checkUpdates() {
        updates?.check()
    }

    package func setPanelVisible(_ visible: Bool) {
        let wasVisible = panelVisible
        panelVisible = visible
        if visible {
            loginFallbackTask?.cancel()
            loginFallbackTask = nil
        }
        controls.panel.presented = visible
        controls.panel.update(visible: visible, key: visible && panelKeyFocused, appActive: appActive)
        if visible && !wasVisible {
            if !sample, let app = NSApp, !app.isActive {
                app.activate(ignoringOtherApps: true)
            }
            bringPanelToFrontIfPresent()
            // Match Variant A's throttled headset, metrics, and login-item reopen refresh (A-S5-23).
            refreshOnReopen()
        } else if !visible {
            if controls.quickSource == .panel {
                controls.release()
            }
            controls.panel.invalidateEdits()
        }
        cancel3DDragIfHeroUnavailable()
        refreshControlEpoch()
        scheduleCalibrationNoticeIfNeeded()
        signalWake()
    }
}
