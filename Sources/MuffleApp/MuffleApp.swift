import AppKit
import Sparkle
import MuffleLink
import SwiftUI

@main
struct MuffleApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: HeadsetModel { AppDelegate.model }
    private var watcher: BluetoothWatcher { AppDelegate.watcher }

    init() {
        // The bundle sets LSUIElement; this also keeps a bare `swift run` out of the Dock.
        NSApplication.shared.setActivationPolicy(.accessory)
        // A menu bar app has no windows most of the time; macOS must not tidy it away as idle.
        ProcessInfo.processInfo.disableAutomaticTermination("Muffle lives in the menu bar")
        Snapshot.runIfRequested()
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model, loginItem: AppDelegate.loginItem, updates: AppDelegate.updates)
                .onAppear {
                    watcher.start(
                        onConnect: { model.connect(background: true) },
                        onFallback: { model.retryInBackground() }
                    )
                    model.refresh()
                    AppDelegate.loginItem.reload()
                }
        } label: {
            Image(systemName: Symbols.headphones(connected: model.isConnected))
                .accessibilityLabel(model.isConnected ? "Muffle, connected" : "Muffle, not connected")
                .task {
                    // Connect at launch, before the panel is ever opened.
                    watcher.start(
                        onConnect: { model.connect(background: true) },
                        onFallback: { model.retryInBackground() }
                    )
                    model.connect()
                }
        }
        .menuBarExtraStyle(.window)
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

/// Standalone draggable panel window with traffic-light buttons blended into the dark background.
@MainActor
private final class PanelWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        close()
    }
}

/// Opens the panel as a small draggable window when Muffle is launched directly or when a notched
/// Mac hides the menu bar icon under the camera housing.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let model = HeadsetModel()
    static let loginItem = LoginItem()
    /// Checks the feed in Info.plist (SUFeedURL) and installs updates signed with the key in
    /// SUPublicEDKey. Sparkle asks on the second launch whether to check automatically.
    static let updates = UpdateController()
    static let watcher = BluetoothWatcher()
    private var window: NSWindow?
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
        // Start connecting immediately rather than waiting for SwiftUI's menu bar label task.
        Self.watcher.start(
            onConnect: { Self.model.connect(background: true) },
            onFallback: { Self.model.retryInBackground() }
        )
        Self.model.connect()

        if !launchedAtLogin {
            // Opened by hand: show the panel right away at top-right, no launch delay.
            showWindow()
        } else {
            // At login, stay quietly in the menu bar unless the notch hides the icon.
            Task { @MainActor in
                for _ in 0..<15 {
                    if Self.statusItemIsVisible() { return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if !Self.statusItemIsVisible() { self.showWindow() }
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
        showWindow()
        return false
    }

    func showWindow() {
        let panel: NSWindow
        if let existing = window {
            panel = existing
        } else {
            // Extend the dark ground under the transparent titlebar so traffic lights blend seamlessly
            // into the panel, with a clean drag area across the top.
            let content = VStack(spacing: 0) {
                Color.clear.frame(height: 20)
                PanelView(model: Self.model, loginItem: Self.loginItem, updates: Self.updates)
            }
            .background(Theme.ground)

            let host = NSHostingController(rootView: content)
            host.safeAreaRegions = []
            // Bind min, intrinsic, and max sizes so the window grows/shrinks cleanly as content
            // changes (Connecting -> Connected -> Ambient slider).
            host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]

            let created = PanelWindow(contentViewController: host)
            created.styleMask = [.titled, .closable, .fullSizeContentView]
            created.title = "Muffle"
            created.titleVisibility = .hidden
            created.titlebarAppearsTransparent = true
            created.titlebarSeparatorStyle = .none
            created.backgroundColor = NSColor(srgbRed: 0.090, green: 0.094, blue: 0.102, alpha: 1)
            created.isReleasedWhenClosed = false
            created.appearance = NSAppearance(named: .darkAqua)
            positionWindow(created)
            window = created
            panel = created
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        Self.model.refresh()
        Self.loginItem.reload()
    }

    private func positionWindow(_ panel: NSWindow) {
        panel.layoutIfNeeded()
        let width = max(panel.frame.width, 320)
        let margin: CGFloat = 12
        if let screen = NSScreen.main {
            let area = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - width - margin, y: area.maxY - 8))
        } else {
            panel.center()
        }
    }

    /// On-screen frame and display of the status item when not hidden under the notch.
    static func statusItemOnScreen() -> (frame: NSRect, screen: NSScreen)? {
        // An app can have several status bar windows; only one is on screen (the others sit at y = -34).
        let onScreen = NSApp.windows
            .filter { String(describing: type(of: $0)).contains("StatusBar") }
            .compactMap { window in NSScreen.screens.first { $0.frame.intersects(window.frame) }.map { (window.frame, $0) } }
        guard let (frame, screen) = onScreen.first else { return nil }
        guard let right = screen.auxiliaryTopRightArea, let left = screen.auxiliaryTopLeftArea else {
            return (frame, screen)  // no notch
        }
        let notch = NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
        guard !frame.intersects(notch), frame.minX >= screen.frame.minX else { return nil }
        return (frame, screen)
    }

    /// False when the status item sits under the notch (outside the areas beside it) or off screen.
    static func statusItemIsVisible() -> Bool {
        statusItemOnScreen() != nil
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
