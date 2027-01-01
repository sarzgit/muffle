import AppKit
import Sparkle
import MuffleLink
import Observation
import os

/// Strictly ordered thread-safe FIFO for workspace, screen-lock, and session notifications so
/// mixed-thread sleep/wake and session transitions can never overtake an earlier off-main
/// notification and leave controls in the wrong lock state (A-S5-71).
package final class OrderedNotificationRelay<Event: Sendable>: @unchecked Sendable {
    package typealias MainScheduler = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void

    private struct State {
        var events: [Event] = []
        var drainScheduled = false
        var handler: (@MainActor @Sendable (Event) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let scheduleOffMain: MainScheduler

    nonisolated package static func defaultScheduleOffMain(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(work)
        }
    }

    package init(scheduleOffMain: @escaping MainScheduler = OrderedNotificationRelay.defaultScheduleOffMain) {
        self.scheduleOffMain = scheduleOffMain
    }

    package func attachHandler(_ handler: @escaping @MainActor @Sendable (Event) -> Void) {
        lock.withLock { $0.handler = handler }
    }

    nonisolated package func enqueue(_ event: Event) {
        if Thread.isMainThread {
            lock.withLock { $0.events.append(event) }
            MainActor.assumeIsolated {
                self.drainOnMain(fromScheduledDrain: false)
            }
            return
        }
        let shouldSchedule = lock.withLock { state -> Bool in
            state.events.append(event)
            if state.drainScheduled { return false }
            state.drainScheduled = true
            return true
        }
        if shouldSchedule {
            scheduleOffMain {
                self.drainOnMain(fromScheduledDrain: true)
            }
        }
    }

    @MainActor
    private func drainOnMain(fromScheduledDrain: Bool) {
        var clearScheduled = fromScheduledDrain
        while true {
            let shouldClear = clearScheduled
            clearScheduled = false
            let (batch, handler) = lock.withLock { state -> ([Event], (@MainActor @Sendable (Event) -> Void)?) in
                if shouldClear {
                    state.drainScheduled = false
                }
                if state.events.isEmpty { return ([], nil) }
                let copy = state.events
                state.events.removeAll(keepingCapacity: true)
                return (copy, state.handler)
            }
            if batch.isEmpty { return }
            guard let handler else { continue }
            for event in batch {
                handler(event)
            }
        }
    }
}

@MainActor
package enum MuffleMain {
    package static func run() {
        let app = NSApplication.shared
        // The bundle sets LSUIElement; this also keeps a bare `swift run` out of the Dock.
        app.setActivationPolicy(.accessory)
        // A menu bar app has no windows most of the time; macOS must not tidy it away as idle.
        ProcessInfo.processInfo.disableAutomaticTermination("Muffle lives in the menu bar")
        Snapshot.runIfRequested()
        guard Startup.begin() else { return }
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

enum Symbols {
    /// `headphones.slash` only exists from macOS 15; on Sonoma the plain symbol is used for both states.
    static func headphones(connected: Bool) -> String {
        if connected { return "headphones" }
        if #available(macOS 15, *) { return "headphones.slash" }
        return "headphones"
    }
}

/// Standalone draggable panel window with lightweight custom traffic-light chrome
/// (avoiding macOS titled-window CoreUI/Glass framework overhead while preserving
/// drag, close button, keyboard shortcuts, and window accessibility).
@MainActor
final class PanelWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performClose(_ sender: Any?) {
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                close()
                return true
            case "q":
                NSApp.terminate(nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Shared login-launch detection and hidden-status-item fallback reused by both Variant A and Variant B (A-S5-44).
@MainActor
package enum LaunchBehavior {
    /// Detects macOS Login Item launch while the initial kAEOpenApplication AppleEvent is current.
    package static func isLaunchedAtLogin(
        event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent
    ) -> Bool {
        event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    package static func isOnScreen(_ frame: NSRect, screen: NSRect) -> Bool {
        frame.width > 0 && frame.height > 0 && screen.intersects(frame)
    }

    /// On-screen frame and display of a menu bar status item when not hidden under the notch.
    package static func statusItemOnScreen(_ statusItem: NSStatusItem?) -> (frame: NSRect, screen: NSScreen)? {
        guard let buttonWindow = statusItem?.button?.window else { return nil }
        let frame = buttonWindow.frame
        // Before WindowServer lays out a newly created status item, its frame can sit at (0, 0, 0, 0).
        guard let screen = buttonWindow.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else { return nil }
        guard isOnScreen(frame, screen: screen.frame) else { return nil }
        guard let right = screen.auxiliaryTopRightArea, let left = screen.auxiliaryTopLeftArea else {
            return (frame, screen)  // no notch
        }
        let notch = NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
        guard !frame.intersects(notch), frame.minX >= screen.frame.minX else { return nil }
        return (frame, screen)
    }

    /// False when the status item sits under the notch (outside the areas beside it) or off screen.
    package static func statusItemIsVisible(_ statusItem: NSStatusItem?) -> Bool {
        statusItemOnScreen(statusItem) != nil
    }

    /// Polls status-item visibility during quiet login launch and invokes `onStillHidden` only if
    /// the menu bar icon stays hidden under the notch across all checks.
    @discardableResult
    package static func startHiddenStatusItemFallback(
        checks: Int = 15,
        interval: Duration = .milliseconds(100),
        isVisible: @escaping @MainActor () -> Bool,
        onStillHidden: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            for _ in 0..<checks {
                if Task.isCancelled { return }
                if isVisible() { return }
                try? await Task.sleep(for: interval)
            }
            if !Task.isCancelled && !isVisible() {
                onStillHidden()
            }
        }
    }
}

/// Owns the menu bar status item and Muffle's single draggable panel window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var injectedControls: SceneController?
    private lazy var controls: SceneController = injectedControls ?? SceneController(model: Self.model)
    private let workspaceRelay: OrderedNotificationRelay<Notification.Name>
    private var sleeping = false
    private var screenLocked = false
    private var inactiveSession = false
    private var terminating = false
    private let panelSize = PanelSize()

    init(
        controls: SceneController? = nil,
        workspaceScheduler: @escaping OrderedNotificationRelay<Notification.Name>.MainScheduler = OrderedNotificationRelay<Notification.Name>.defaultScheduleOffMain
    ) {
        self.injectedControls = controls
        self.workspaceRelay = OrderedNotificationRelay(scheduleOffMain: workspaceScheduler)
        super.init()
        self.workspaceRelay.attachHandler { [weak self] name in
            self?.handleWorkspaceChanged(name)
        }
    }

    static let model = HeadsetModel()
    static let loginItem = LoginItem()
    /// Checks the feed in Info.plist (SUFeedURL) and installs updates signed with the key in
    /// SUPublicEDKey. Sparkle asks on the second launch whether to check automatically.
    static let updates = UpdateController()
    static let watcher = BluetoothWatcher()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var panelController: CremaWindowController?
    private var lastStatusSymbol: String?
    private var lastStatusLabel: String?
    /// Read before launch finishes, while the launch event is still current.
    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        launchedAtLogin = LaunchBehavior.isLaunchedAtLogin()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from Downloads or a disk image: offer to install into Applications first.
        if AppMover.offerIfNeeded() { return }
        controls.start()
        observeWorkspace()
        setupStatusItem()
        Self.watcher.start(
            onConnect: { Self.model.connect(background: true) },
            onFallback: { Self.model.retryInBackground() }
        )
        Self.model.connect()

        if !launchedAtLogin {
            // Opened by hand: show the panel right away under the menu bar icon.
            showWindow(resetPosition: true)
        } else {
            // At login, stay quietly in the menu bar unless the notch hides the icon.
            LaunchBehavior.startHiddenStatusItemFallback(
                isVisible: { self.statusItemIsVisible() },
                onStillHidden: { self.showWindow(resetPosition: true) }
            )
        }

        // Start Sparkle just after launch settles so updater setup never delays first paint.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            Self.updates.startIfNeeded()
        }
    }

    /// Opening Muffle again (Spotlight, Finder, Launchpad) brings the panel window to the front.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow(resetPosition: !(window?.isVisible ?? false))
        return false
    }

    private func observeWorkspace() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(self, selector: #selector(workspaceChanged), name: name, object: nil)
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(workspaceChanged), name: Notification.Name(name), object: nil)
        }
    }

    @objc nonisolated func workspaceChanged(_ note: Notification) {
        workspaceRelay.enqueue(note.name)
    }

    private func handleWorkspaceChanged(_ name: Notification.Name) {
        guard !terminating else { return }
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
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        controls.setLocked(true)
        guard controls.quickSource != nil else { return .terminateNow }
        Task {
            _ = await controls.finishHold()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.watcher.stop()
        controls.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func windowWillClose(_ notification: Notification) {
        if let closed = notification.object as? NSWindow, closed === window {
            panelController?.handleWindowClose()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if controls.quickSource == .panel { controls.release() }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        panelSize.update(window?.screen)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        panelSize.update(window?.screen)
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(toggleWindow)
        }
        statusItem = item
        observeConnectionState()
    }

    private func observeConnectionState() {
        withObservationTracking {
            updateStatusIcon()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeConnectionState()
            }
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let connected = Self.model.isConnected
        let label = connected ? "Muffle, connected" : "Muffle, not connected"
        let attention = !controls.locked && controls.issue != nil && !controls.overlay
        let symbol = attention ? "exclamationmark.triangle" : Symbols.headphones(connected: connected)
        let accessibilityLabel = attention ? "Muffle needs attention" : label
        guard symbol != lastStatusSymbol || accessibilityLabel != lastStatusLabel else { return }
        lastStatusSymbol = symbol
        lastStatusLabel = accessibilityLabel
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.setAccessibilityLabel(accessibilityLabel)
    }

    @objc private func toggleWindow() {
        if let window, window.isVisible {
            window.close()
        } else {
            showWindow(resetPosition: true)
        }
    }

    func showWindow(resetPosition: Bool = true) {
        let placement = resetPosition ? statusItemOnScreen() : nil
        panelSize.prepareForOpen(resetPosition: resetPosition,
                                 windowHeight: window?.screen?.visibleFrame.height,
                                 targetHeight: (placement?.screen ?? NSScreen.main)?.visibleFrame.height)
        let panel: NSWindow
        if let existing = window {
            panel = existing
            panelController?.prepareForDisplay()
        } else {
            let controller = CremaWindowController(
                size: panelSize,
                loginItem: Self.loginItem,
                updates: Self.updates,
                controller: controls
            )
            _ = controller.view

            let created = PanelWindow(
                contentRect: NSRect(x: 0, y: 0, width: 398, height: controller.fittedWindowHeight),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            created.title = "Muffle"
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.isMovable = true
            created.isReleasedWhenClosed = false
            created.animationBehavior = .none
            created.appearance = NSAppearance(named: .darkAqua)
            created.delegate = self
            created.contentViewController = controller
            created.setContentSize(NSSize(width: 398, height: controller.fittedWindowHeight))
            window = created
            panelController = controller
            controller.prepareForDisplay()
            panel = created
        }
        if resetPosition {
            positionWindow(panel, placement: placement)
        }
        // Activate before ordering so WindowServer presents the panel directly as active/key in one pass.
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
        // Clear initial automatic focus synchronously before frame 1 commits (Tab still focuses controls).
        if panel.firstResponder !== panel {
            panel.makeFirstResponder(nil)
        }
        DispatchQueue.main.async {
            self.controls.metrics.refreshDisplayState()
            Self.model.refresh()
            Self.loginItem.reload()
        }
    }

    private func positionWindow(_ panel: NSWindow, placement: (frame: NSRect, screen: NSScreen)?) {
        let width = max(panel.frame.width, 398)
        let margin: CGFloat = 12
        let targetTopLeft: NSPoint?
        if let (iconFrame, screen) = placement {
            let area = screen.visibleFrame
            let idealX = iconFrame.midX - width / 2
            let x = min(max(idealX, area.minX + margin), area.maxX - width - margin)
            targetTopLeft = NSPoint(x: x, y: area.maxY - 8)
        } else if let screen = NSScreen.main {
            let area = screen.visibleFrame
            targetTopLeft = NSPoint(x: area.maxX - width - margin, y: area.maxY - 8)
        } else {
            targetTopLeft = nil
        }
        if let target = targetTopLeft {
            let currentTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
            if abs(currentTopLeft.x - target.x) > 0.5 || abs(currentTopLeft.y - target.y) > 0.5 {
                panel.setFrameTopLeftPoint(target)
            }
        } else {
            panel.center()
        }
    }

    static func isOnScreen(_ frame: NSRect, screen: NSRect) -> Bool {
        LaunchBehavior.isOnScreen(frame, screen: screen)
    }

    /// On-screen frame and display of the status item when not hidden under the notch.
    private func statusItemOnScreen() -> (frame: NSRect, screen: NSScreen)? {
        LaunchBehavior.statusItemOnScreen(statusItem)
    }

    /// False when the status item sits under the notch (outside the areas beside it) or off screen.
    private func statusItemIsVisible() -> Bool {
        LaunchBehavior.statusItemIsVisible(statusItem)
    }
}

@MainActor @Observable
final class PanelSize {
    var available: CGFloat = 680
    func update(_ screen: NSScreen?) {
        updateHeight(screen?.visibleFrame.height)
    }

    func prepareForOpen(resetPosition: Bool, windowHeight: CGFloat?, targetHeight: CGFloat?) {
        updateHeight(resetPosition ? targetHeight ?? windowHeight : windowHeight ?? targetHeight)
    }

    private func updateHeight(_ height: CGFloat?) {
        guard let height else { return }
        let next = max(120, height - 44)
        if available != next { available = next }
    }
}

/// Sparkle's standard updater.
///
/// Scheduled checks use Sparkle's gentle reminders: Muffle has no Dock icon, so instead of pulling
/// focus away from whatever you're doing, a found update shows as "Update available" in the panel
/// footer, and the update window opens when you click it.
@MainActor
@Observable
final class UpdateController: NSObject, SPUStandardUserDriverDelegate, SPUUpdaterDelegate {
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    /// A scheduled check found an update the user hasn't looked at yet.
    private(set) var updateAvailable = false

    func startIfNeeded() {
        guard controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
    }

    func check() {
        startIfNeeded()
        updateAvailable = false
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    /// The feed is served with a 5-minute cache, both by GitHub and by macOS on this Mac, so a check
    /// right after a release could still see the old feed. A query value that changes on every check
    /// skips both caches; the feed's signature covers its contents, not its address.
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        let base = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        return base.map { "\($0)?check=\(Int(Date().timeIntervalSince1970))" }
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Only show Sparkle's window straight away when it would get focus anyway (e.g. right after
        // launch); otherwise the panel shows the reminder.
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !state.userInitiated, !handleShowingUpdate else { return }
        Task { @MainActor in self.updateAvailable = true }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        Task { @MainActor in self.updateAvailable = false }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in self.updateAvailable = false }
    }
}
