import AppKit
import SwiftUI

/// Both launch and reopen use this window, including Macs where the notch hides the menu item.
@MainActor
final class CremaWindowController: NSViewController {
    private let size: PanelSize
    private let controls: SceneController
    private let login: LoginItem
    private let updates: UpdateController?
    private let snapshot: Bool
    private var visibility: PanelVisibility { controls.panel }
    private let viewport = NSScrollView()
    private var resizeScheduled = false
    private(set) var fittedWindowHeight: CGFloat = 160

    init(size: PanelSize, loginItem: LoginItem, updates: UpdateController? = nil,
         controller: SceneController, snapshot: Bool = false) {
        self.size = size
        controls = controller
        login = loginItem
        self.updates = updates
        self.snapshot = controller.sample && snapshot
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let panel = CremaPanel(controls: controls, login: login, updates: updates,
                               snapshot: snapshot, close: { [weak self] in self?.view.window?.performClose(nil) })
        if snapshot {
            visibility.presented = true
            view = NSHostingView(rootView: panel)
            return
        }
        let host = CremaHost(rootView: panel)
        viewport.frame = NSRect(x: 0, y: 0, width: 398, height: fittedWindowHeight)
        viewport.drawsBackground = false
        viewport.hasVerticalScroller = true
        viewport.scrollerStyle = .overlay
        viewport.autohidesScrollers = true
        viewport.wantsLayer = true
        viewport.layer?.cornerRadius = 14
        viewport.layer?.masksToBounds = true
        viewport.documentView = host
        view = viewport
        host.measure = { [weak self] in self?.scheduleFit() }
        observeLayout()
        let center = NotificationCenter.default
        viewport.contentView.postsBoundsChangedNotifications = true
        center.addObserver(self, selector: #selector(viewportChanged(_:)),
                           name: NSView.boundsDidChangeNotification, object: viewport.contentView)
        for event in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                      NSWindow.didResignKeyNotification, NSApplication.didBecomeActiveNotification,
                      NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(activityChanged(_:)), name: event, object: nil)
        }
    }

    @objc private func viewportChanged(_ note: Notification) {
        updateHeaderVisibility()
    }

    // An active panel can be scrolled past its header on a short display.
    private func updateHeaderVisibility() {
        guard let document = viewport.documentView else { return }
        let y = document.isFlipped ? document.bounds.minY : document.bounds.maxY - ConsoleLayout.dome
        let header = NSRect(x: document.bounds.minX, y: y, width: document.bounds.width, height: ConsoleLayout.dome)
        let visible = viewport.documentVisibleRect.contains(header)
        if visibility.headerVisible != visible { visibility.headerVisible = visible }
    }

    @objc private func activityChanged(_ note: Notification) {
        if let window = note.object as? NSWindow, window !== view.window { return }
        updateVisibility()
    }

    private func observeLayout() {
        withObservationTracking {
            // AppKit can defer intrinsic size invalidation until after a hidden
            // window is shown. Observe the inputs that add or remove rows too.
            _ = size.available
            _ = controls.showHistory
            _ = controls.issue
            _ = controls.library.storageError
            _ = controls.model.connection
            _ = controls.model.message
            _ = controls.model.profile.status
            _ = controls.model.liveNoise?.mode
            _ = controls.model.liveEarbuds != nil
            _ = controls.model.liveDSEE != nil
            _ = login.error
            if controls.showHistory { _ = controls.metrics.dataRevision }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeLayout()
                self?.scheduleFit()
            }
        }
    }

    private func scheduleFit() {
        guard visibility.presented, !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.resizeScheduled = false
            self?.measurePanel()
        }
    }

    private func measurePanel() {
        guard visibility.presented, let document = viewport.documentView else { return }
        let ideal = document.fittingSize
        let full = CGSize(width: ceil(ideal.width), height: ceil(ideal.height))
        guard full.width > 0, full.height > 0 else { return }
        if document.frame.size != full { document.setFrameSize(full) }
        fit(CGSize(width: full.width, height: min(full.height, size.available)))
        updateHeaderVisibility()
    }

    private func fit(_ proposed: CGSize) {
        guard proposed.width > 0, proposed.height > 0 else { return }
        fittedWindowHeight = ceil(proposed.height)
        let content = CGSize(width: ceil(proposed.width), height: fittedWindowHeight)
        guard let window = view.window else { return }
        let old = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: old.minX, y: old.maxY - frame.height)
        if let area = window.screen?.visibleFrame {
            frame.origin.x = max(area.minX, min(frame.minX, area.maxX - frame.width))
            frame.origin.y = max(area.minY, min(frame.minY, area.maxY - frame.height))
        }
        if old != frame {
            window.setFrame(frame, display: window.isVisible, animate: false)
            window.invalidateShadow()
        }
    }

    func prepareForDisplay() {
        visibility.presented = true
        updateVisibility()
        measurePanel()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateVisibility()
    }

    private func updateVisibility() {
        let window = view.window
        updateHeaderVisibility()
        visibility.update(visible: window?.isVisible == true && window?.occlusionState.contains(.visible) == true,
                          key: window?.isKeyWindow == true, appActive: NSApp.isActive)
    }

    func handleWindowClose() {
        visibility.presented = false
        if controls.quickSource == .panel { controls.release() }
    }

    var snapshotContentView: NSView { view }
    func layoutForSnapshot() -> NSSize {
        let fitting = view.fittingSize
        let result = NSSize(width: ceil(fitting.width), height: ceil(fitting.height))
        view.setFrameSize(result)
        view.layoutSubtreeIfNeeded()
        return result
    }
}

@MainActor @Observable
final class PanelVisibility {
    var presented = false {
        didSet { if !presented { invalidateEdits() } }
    }
    private(set) var visible = false
    private(set) var focused = false
    var headerVisible = false

    func update(visible: Bool, key: Bool, appActive: Bool) {
        self.visible = visible
        focused = key && appActive
    }

    private(set) var revision: UInt64 = 0

    func invalidateEdits() { revision &+= 1 }
}

extension SceneController {
    // A child popover can take key focus without hiding the headphone panel.
    var canShowPanelDetail: Bool { panel.presented && panel.visible && !locked }
    var animatePanel: Bool { canShowPanelDetail && panel.focused }

    var canEditPanel: Bool {
        panel.presented && !showHistory && !locked && !busy && model.isConnected
    }
}

/// A close and reopen (or lock and unlock) can both happen before SwiftUI redraws.
struct PanelEdit: Equatable {
    let controls: SceneController
    private let revision: UInt64

    @MainActor init(_ controls: SceneController) {
        self.controls = controls
        revision = controls.panel.revision
    }

    @MainActor var permitted: Bool {
        controls.panel.revision == revision && controls.canEditPanel
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controls === rhs.controls && lhs.revision == rhs.revision
    }
}

/// SwiftUI geometry preferences may not fire before a hidden window opens.
private final class CremaHost: NSHostingView<CremaPanel> {
    var measure: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        measure?()
    }
}
