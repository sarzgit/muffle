import AppKit
import Sparkle
import MuffleLink
import SwiftUI

@main
@MainActor
enum MuffleMain {
    static func main() {
        let app = NSApplication.shared
        // The bundle sets LSUIElement; this also keeps a bare `swift run` out of the Dock.
        app.setActivationPolicy(.accessory)
        // A menu bar app has no windows most of the time; macOS must not tidy it away as idle.
        ProcessInfo.processInfo.disableAutomaticTermination("Muffle lives in the menu bar")
        Snapshot.runIfRequested()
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

/// Owns the menu bar status item and Muffle's single draggable panel window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private lazy var controls = SceneController(model: Self.model)
    private var sleeping = false
    private var screenLocked = false
    private var inactiveSession = false
    private var terminating = false
    private let panelSize = PanelSize()

    static let model = HeadsetModel()
    static let loginItem = LoginItem()
    /// Checks the feed in Info.plist (SUFeedURL) and installs updates signed with the key in
    /// SUPublicEDKey. Sparkle asks on the second launch whether to check automatically.
    static let updates = UpdateController()
    static let watcher = BluetoothWatcher()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var panelController: NativePanelViewController?
    private var lastStatusSymbol: String?
    private var lastStatusLabel: String?
    /// Read before launch finishes, while the launch event is still current.
    private var launchedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opened from Downloads or a disk image: offer to install into Applications first.
        if AppMover.offerIfNeeded() { return }
        controls.start()
        observeWorkspace()
        setupStatusItem()
        // Start connecting immediately.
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
            Task { @MainActor in
                for _ in 0..<15 {
                    if self.statusItemIsVisible() { return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if !self.statusItemIsVisible() { self.showWindow(resetPosition: true) }
            }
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

    @objc private func workspaceChanged(_ note: Notification) {
        switch note.name {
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
        controls.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func windowWillClose(_ notification: Notification) {
        if let closed = notification.object as? NSWindow, closed === window {
            panelController?.handleWindowClose()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let key = notification.object as? NSWindow, key === window {
            panelController?.setWindowKeyState(true)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let resigned = notification.object as? NSWindow, resigned === window {
            panelController?.setWindowKeyState(false)
        }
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
            // Borderless rounded panel with lightweight native drag strip and close button avoids
            // macOS titled-window CoreUI/Glass overhead while preserving drag, close, and AX semantics.
            let controller = NativePanelViewController(
                size: panelSize,
                model: Self.model,
                loginItem: Self.loginItem,
                updates: Self.updates,
                controller: controls,
                showWindowChrome: true
            )
            _ = controller.view

            let created = PanelWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: controller.fittedWindowHeight),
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
            created.setContentSize(NSSize(width: 320, height: controller.fittedWindowHeight))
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
        // Kick off background refreshes after frame 1 commits.
        DispatchQueue.main.async {
            self.controls.metrics.refreshDisplayState()
            Self.model.refresh()
            Self.loginItem.reload()
        }
    }

    private func positionWindow(_ panel: NSWindow, placement: (frame: NSRect, screen: NSScreen)?) {
        let width = max(panel.frame.width, 320)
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

    /// On-screen frame and display of the status item when not hidden under the notch.
    private func statusItemOnScreen() -> (frame: NSRect, screen: NSScreen)? {
        guard let buttonWindow = statusItem?.button?.window else { return nil }
        let frame = buttonWindow.frame
        // Before WindowServer lays out a newly created status item, its frame can sit at (0, 0, 0, 0).
        guard frame.width > 0, frame.height > 0, frame.minY > 0 else { return nil }
        guard let screen = buttonWindow.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else { return nil }
        guard let right = screen.auxiliaryTopRightArea, let left = screen.auxiliaryTopLeftArea else {
            return (frame, screen)  // no notch
        }
        let notch = NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
        guard !frame.intersects(notch), frame.minX >= screen.frame.minX else { return nil }
        return (frame, screen)
    }

    /// False when the status item sits under the notch (outside the areas beside it) or off screen.
    private func statusItemIsVisible() -> Bool {
        statusItemOnScreen() != nil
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

struct SizedPanel: View {
    let size: PanelSize
    let controller: SceneController
    @State private var naturalHeight: CGFloat = 0
    private var bodyContent: some View {
        PanelView(model: controller.model, loginItem: AppDelegate.loginItem,
                  updates: AppDelegate.updates, controller: controller)
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 20)
            // Keep a single panel identity as the display height changes. In
            // particular, resizing must not restart a hold or discard a chart selection.
            ScrollView {
                bodyContent.fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { naturalHeight = $0 }
            }
            .scrollDisabled(naturalHeight <= size.available)
            .frame(width: 320, height: min(naturalHeight > 0 ? naturalHeight : 180, size.available))
        }
        .background(Theme.ground)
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
