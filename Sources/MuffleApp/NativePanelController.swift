import AppKit
import MuffleLink
import MuffleWire
import Observation
import QuartzCore

/// Native AppKit menu-bar panel controller with 1:1 visual, accessibility, keyboard, and behavioural
/// parity with `PanelView`, avoiding SwiftUI/AttributeGraph and heavy CoreUI widget overhead on the hot path.
@MainActor
final class NativePanelViewController: NSViewController {
    private let panelWidth: CGFloat = 320
    private let titlebarSpacer: CGFloat = 20

    let size: PanelSize
    let model: HeadsetModel
    let loginItem: LoginItem
    let updates: UpdateController?
    let showUpdatesButton: Bool
    let controller: SceneController
    let showWindowChrome: Bool

    private let rootView = FlippedView()
    private var titlebarView: NativeWindowTitlebarView?
    private let contentStack = FlippedView()
    private var scrollView: ConditionalScrollView?
    private var usingScrollView = false

    // Lazy cards so unused states (e.g. disconnected, Ambient, History, Issue) allocate zero views.
    private var headerCard: NativeHeaderCard?
    private var sceneCard: NativeSceneStripCard?
    private var noiseCard: NativeNoiseCard?
    private var eqCard: NativeEqualizerCard?
    private var dseeCard: NativeDSEECard?
    private var quickListenRow: NativeQuickListenRow?
    private var unavailableCard: NativeUnavailableCard?
    private var notSupportedCard: NativeNotSupportedCard?
    private var historyView: NativeHistoryPanelView?
    private var issueBanner: NativeIssueBanner?

    // Always-present lightweight bottom sections
    private let auxRow: NativeAuxRow
    private let dividerView = FlippedView()
    private let footerView: NativeFooterView

    private var observationArmed = false
    private var watchingDisconnect = false
    private var isVisibleOnScreen = false
    private var needsSync = true
    private var syncScheduled = false
    private(set) var naturalHeight: CGFloat = 180
    private(set) var fittedWindowHeight: CGFloat = 200

    var snapshotContentView: NSView { contentStack }

    init(
        size: PanelSize,
        model: HeadsetModel,
        loginItem: LoginItem,
        updates: UpdateController? = nil,
        showUpdatesButton: Bool = false,
        controller: SceneController,
        showWindowChrome: Bool = false
    ) {
        self.size = size
        self.model = model
        self.loginItem = loginItem
        self.updates = updates
        self.showUpdatesButton = showUpdatesButton
        self.controller = controller
        self.showWindowChrome = showWindowChrome
        self.auxRow = NativeAuxRow(controller: controller)
        self.footerView = NativeFooterView(
            model: model,
            loginItem: loginItem,
            updates: updates,
            showUpdatesButton: showUpdatesButton,
            sample: controller.sample
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        rootView.layer?.backgroundColor = Theme.nsGround.cgColor
        if showWindowChrome {
            rootView.layer?.cornerRadius = 10
            rootView.layer?.masksToBounds = true
            rootView.layer?.borderWidth = 1
            rootView.layer?.borderColor = Theme.nsRule.cgColor
            let bar = NativeWindowTitlebarView()
            rootView.addSubview(bar)
            titlebarView = bar
        }
        contentStack.layer?.backgroundColor = Theme.nsGround.cgColor
        dividerView.layer?.backgroundColor = Theme.nsRule.cgColor

        contentStack.addSubview(auxRow)
        contentStack.addSubview(dividerView)
        contentStack.addSubview(footerView)

        rootView.addSubview(contentStack)
        self.view = rootView

        armObservationAndSync(resizeWindow: false)
    }

    func prepareForDisplay() {
        isVisibleOnScreen = true
        if needsSync || !observationArmed {
            armObservationAndSync(resizeWindow: true)
        } else if historyView != nil || fittedWindowHeight != min(naturalHeight, size.available) + titlebarSpacer {
            // Refresh calendar data and apply a new display cap before the first frame.
            // Screen observation alone schedules its callback after reopening.
            syncNow(resizeWindow: true)
        }
    }

    func setWindowKeyState(_ isKey: Bool) {
        titlebarView?.setActive(isKey)
    }

    func handleWindowClose() {
        isVisibleOnScreen = false
        titlebarView?.setActive(false)
        if model.isConnected {
            cancelControlInteractions()
        } else {
            releaseConnectedCards()
        }
        if hasMountedConnectedCards && !watchingDisconnect {
            // Display observation stops after the first hidden update. Keep listening
            // for a disconnect without laying out or polling the closed panel.
            watchingDisconnect = true
            withObservationTracking {
                _ = model.isConnected
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.watchingDisconnect = false
                    if !self.isVisibleOnScreen && !self.model.isConnected {
                        self.releaseConnectedCards()
                        self.needsSync = true
                    }
                }
            }
        }
        if !controller.showHistory {
            releaseHistoryView()
        }
    }

    private func cancelControlInteractions() {
        headerCard?.closePopover()
        noiseCard?.cancelPendingSend()
        eqCard?.dropPendingEdit()
        quickListenRow?.releaseIfNeeded()
    }

    private func releaseConnectedCards() {
        cancelControlInteractions()
        headerCard?.removeFromSuperview()
        headerCard = nil
        sceneCard?.removeFromSuperview()
        sceneCard = nil
        noiseCard?.removeFromSuperview()
        noiseCard = nil
        eqCard?.removeFromSuperview()
        eqCard = nil
        dseeCard?.removeFromSuperview()
        dseeCard = nil
        quickListenRow?.removeFromSuperview()
        quickListenRow = nil
    }

    private func releaseHistoryView() {
        historyView?.removeFromSuperview()
        historyView = nil
    }

    private func releaseUnavailableCard() {
        unavailableCard?.removeFromSuperview()
        unavailableCard = nil
    }

    private func releaseNotSupportedCard() {
        notSupportedCard?.removeFromSuperview()
        notSupportedCard = nil
    }

    var hasMountedConnectedCards: Bool {
        headerCard != nil || sceneCard != nil || noiseCard != nil
            || eqCard != nil || dseeCard != nil || quickListenRow != nil
    }

    var closeButtonForTesting: NSView? {
        titlebarView?.closeButtonView
    }

    /// Used by snapshots and tests to measure and lay out synchronously without a visible window.
    func layoutForSnapshot() -> NSSize {
        _ = view
        syncNow(resizeWindow: false)
        return NSSize(width: panelWidth, height: naturalHeight)
    }

    private func armObservationAndSync(resizeWindow: Bool) {
        observationArmed = true
        withObservationTracking {
            syncNow(resizeWindow: resizeWindow)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleObservedChange()
            }
        }
    }

    private func handleObservedChange() {
        observationArmed = false
        needsSync = true
        guard isVisibleOnScreen else { return }
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            guard self.isVisibleOnScreen else { return }
            self.armObservationAndSync(resizeWindow: true)
        }
    }

    private func ensureHeaderCard() -> NativeHeaderCard {
        if let existing = headerCard { return existing }
        let card = NativeHeaderCard()
        card.onOpenBatterySettings = { [weak self] in self?.controller.manage(.data) }
        contentStack.addSubview(card)
        headerCard = card
        return card
    }

    private func ensureSceneCard() -> NativeSceneStripCard {
        if let existing = sceneCard { return existing }
        let card = NativeSceneStripCard(controller: controller)
        contentStack.addSubview(card)
        sceneCard = card
        return card
    }

    private func ensureNoiseCard() -> NativeNoiseCard {
        if let existing = noiseCard { return existing }
        let card = NativeNoiseCard(model: model)
        contentStack.addSubview(card)
        noiseCard = card
        return card
    }

    private func ensureEqCard() -> NativeEqualizerCard {
        if let existing = eqCard { return existing }
        let card = NativeEqualizerCard(model: model)
        contentStack.addSubview(card)
        eqCard = card
        return card
    }

    private func ensureDSEECard() -> NativeDSEECard {
        if let existing = dseeCard { return existing }
        let card = NativeDSEECard(model: model)
        contentStack.addSubview(card)
        dseeCard = card
        return card
    }

    private func ensureQuickListenRow() -> NativeQuickListenRow {
        if let existing = quickListenRow { return existing }
        let row = NativeQuickListenRow(controller: controller)
        contentStack.addSubview(row)
        quickListenRow = row
        return row
    }

    private func ensureUnavailableCard() -> NativeUnavailableCard {
        if let existing = unavailableCard { return existing }
        let card = NativeUnavailableCard(model: model)
        contentStack.addSubview(card)
        unavailableCard = card
        return card
    }

    private func ensureNotSupportedCard() -> NativeNotSupportedCard {
        if let existing = notSupportedCard { return existing }
        let card = NativeNotSupportedCard(model: model)
        contentStack.addSubview(card)
        notSupportedCard = card
        return card
    }

    private func ensureIssueBanner() -> NativeIssueBanner {
        if let existing = issueBanner { return existing }
        let banner = NativeIssueBanner(controller: controller)
        contentStack.addSubview(banner)
        issueBanner = banner
        return banner
    }

    private func setHidden(_ view: NSView?, _ hidden: Bool) {
        guard let view, view.isHidden != hidden else { return }
        view.isHidden = hidden
    }

    private func syncNow(resizeWindow: Bool) {
        needsSync = false
        let pad = Theme.gutter
        let innerW = panelWidth - pad * 2
        let gap = Theme.gap

        let showHistory = controller.showHistory
        let isConnected = model.isConnected
        let supported = controller.supported
        let state = model.state
        let busy = controller.busy
        let controlRev = model.controlRevision
        let availableHeight = size.available
        if showHistory { _ = controller.metrics.dataRevision }

        var y = pad

        if showHistory {
            if !isConnected { releaseConnectedCards() }
            else if historyView == nil { cancelControlInteractions() }
            setHidden(headerCard, true)
            setHidden(sceneCard, true)
            setHidden(noiseCard, true)
            setHidden(eqCard, true)
            setHidden(dseeCard, true)
            setHidden(quickListenRow, true)
            setHidden(unavailableCard, true)
            setHidden(notSupportedCard, true)

            let hv: NativeHistoryPanelView
            if let existing = historyView {
                hv = existing
            } else {
                let created = NativeHistoryPanelView(metrics: controller.metrics) { [weak self] in
                    self?.controller.showHistory = false
                }
                created.onPeriodChange = { [weak self] in
                    self?.syncNow(resizeWindow: true)
                }
                contentStack.addSubview(created)
                historyView = created
                hv = created
            }
            setHidden(hv, false)
            let h = hv.syncAndLayout(width: innerW)
            NativeUI.setFrameIfChanged(hv, NSRect(x: pad, y: y, width: innerW, height: h))
            y += h + gap
        } else {
            releaseHistoryView()

            if isConnected {
                releaseUnavailableCard()
                releaseNotSupportedCard()

                let hCard = ensureHeaderCard()
                setHidden(hCard, false)
                let headerH = hCard.syncAndLayout(
                    width: innerW,
                    title: state.model ?? model.deviceName,
                    firmware: state.firmware,
                    codec: state.codec,
                    untested: model.profile.status == .untested,
                    battery: state.battery,
                    earbuds: state.earbuds,
                    supported: supported,
                    batteryLabel: supported ? controller.metrics.batteryLabel : nil,
                    batteryDetail: controller.metrics.batteryDetail,
                    hasConnectedMetricsDevice: controller.metrics.connectedDeviceID != nil
                )
                NativeUI.setFrameIfChanged(hCard, NSRect(x: pad, y: y, width: innerW, height: headerH))
                y += headerH + gap

                if supported {
                    let sCard = ensureSceneCard()
                    setHidden(sCard, false)
                    let sceneH = sCard.syncAndLayout(width: innerW)
                    NativeUI.setFrameIfChanged(sCard, NSRect(x: pad, y: y, width: innerW, height: sceneH))
                    y += sceneH + gap
                } else {
                    setHidden(sceneCard, true)
                }

                if let noise = state.noise {
                    let nCard = ensureNoiseCard()
                    setHidden(nCard, false)
                    let noiseH = nCard.syncAndLayout(
                        width: innerW,
                        noise: noise,
                        controlRevision: controlRev,
                        disabled: busy
                    )
                    NativeUI.setFrameIfChanged(nCard, NSRect(x: pad, y: y, width: innerW, height: noiseH))
                    y += noiseH + gap
                } else {
                    setHidden(noiseCard, true)
                }

                if let eq = state.equalizer {
                    let eCard = ensureEqCard()
                    setHidden(eCard, false)
                    let eqH = eCard.syncAndLayout(
                        width: innerW,
                        setting: eq,
                        capability: state.equalizerCapability,
                        bandFrequencies: state.bandFrequencies,
                        layout: model.profile.equalizer,
                        presetSelections: model.presetSelections,
                        controlRevision: controlRev,
                        disabled: busy
                    )
                    NativeUI.setFrameIfChanged(eCard, NSRect(x: pad, y: y, width: innerW, height: eqH))
                    y += eqH + gap
                } else {
                    setHidden(eqCard, true)
                }

                if let dsee = state.dsee {
                    let dCard = ensureDSEECard()
                    setHidden(dCard, false)
                    let dseeH = dCard.syncAndLayout(width: innerW, isOn: dsee, disabled: busy)
                    NativeUI.setFrameIfChanged(dCard, NSRect(x: pad, y: y, width: innerW, height: dseeH))
                    y += dseeH + gap
                } else {
                    setHidden(dseeCard, true)
                }

                if supported {
                    let ql = ensureQuickListenRow()
                    setHidden(ql, false)
                    ql.sync()
                    let rect = NSRect(x: pad, y: y, width: innerW, height: 32)
                    if ql.frame != rect {
                        ql.frame = rect
                        ql.layoutSubtreeIfNeeded()
                    }
                    y += 32 + gap
                } else {
                    setHidden(quickListenRow, true)
                }
            } else if case .notSupported(let name) = model.connection {
                releaseConnectedCards()
                releaseUnavailableCard()

                let ns = ensureNotSupportedCard()
                setHidden(ns, false)
                let h = ns.syncAndLayout(width: innerW, name: name)
                NativeUI.setFrameIfChanged(ns, NSRect(x: pad, y: y, width: innerW, height: h))
                y += h + gap
            } else {
                releaseConnectedCards()
                releaseNotSupportedCard()

                let un = ensureUnavailableCard()
                setHidden(un, false)
                let h = un.syncAndLayout(width: innerW, connection: model.connection)
                NativeUI.setFrameIfChanged(un, NSRect(x: pad, y: y, width: innerW, height: h))
                y += h + gap
            }
        }

        // Issue banner (lazy: only created when an issue or storage error is present)
        if let issue = controller.issue ?? controller.library.storageError {
            let banner = ensureIssueBanner()
            setHidden(banner, false)
            let issueH = banner.syncAndLayout(width: innerW, issue: issue, canDismiss: controller.issue != nil)
            NativeUI.setFrameIfChanged(banner, NSRect(x: pad, y: y, width: innerW, height: issueH))
            y += issueH + gap
        } else {
            setHidden(issueBanner, true)
        }

        // Aux row (History + Manage)
        let auxH = auxRow.syncAndLayout(width: innerW)
        NativeUI.setFrameIfChanged(auxRow, NSRect(x: pad, y: y, width: innerW, height: auxH))
        y += auxH + gap

        // Divider
        NativeUI.setFrameIfChanged(dividerView, NSRect(x: pad, y: y, width: innerW, height: 1))
        y += 1 + gap

        // Footer
        let footerH = footerView.syncAndLayout(width: innerW)
        NativeUI.setFrameIfChanged(footerView, NSRect(x: pad, y: y, width: innerW, height: footerH))
        y += footerH + pad

        naturalHeight = y
        let needsScroll = naturalHeight > availableHeight
        let visibleContentH = min(naturalHeight, availableHeight)
        let totalWindowH = titlebarSpacer + visibleContentH
        fittedWindowHeight = totalWindowH

        // Mount contentStack directly in rootView on normal displays (zero NSScrollView overhead);
        // lazily wrap in NSScrollView only when the display height caps the panel.
        if needsScroll {
            if !usingScrollView {
                usingScrollView = true
                let sv = scrollView ?? ConditionalScrollView()
                sv.drawsBackground = false
                sv.borderType = .noBorder
                sv.hasVerticalScroller = true
                sv.hasHorizontalScroller = false
                sv.autohidesScrollers = true
                sv.verticalScrollElasticity = .none
                sv.horizontalScrollElasticity = .none
                sv.isScrollEnabled = true
                contentStack.removeFromSuperview()
                sv.documentView = contentStack
                rootView.addSubview(sv)
                scrollView = sv
            }
            NativeUI.setFrameIfChanged(contentStack, NSRect(x: 0, y: 0, width: panelWidth, height: naturalHeight))
            if let sv = scrollView {
                sv.isScrollEnabled = true
                NativeUI.setFrameIfChanged(sv, NSRect(x: 0, y: titlebarSpacer, width: panelWidth, height: visibleContentH))
            }
        } else {
            if usingScrollView {
                usingScrollView = false
                scrollView?.documentView = nil
                scrollView?.removeFromSuperview()
                rootView.addSubview(contentStack)
            }
            NativeUI.setFrameIfChanged(contentStack, NSRect(x: 0, y: titlebarSpacer, width: panelWidth, height: naturalHeight))
        }

        if let bar = titlebarView {
            NativeUI.setFrameIfChanged(bar, NSRect(x: 0, y: 0, width: panelWidth, height: titlebarSpacer))
        }
        NativeUI.setFrameIfChanged(rootView, NSRect(x: 0, y: 0, width: panelWidth, height: totalWindowH))

        if resizeWindow, let window = view.window {
            let current = window.frame
            if abs(current.width - panelWidth) > 0.5 || abs(current.height - totalWindowH) > 0.5 {
                let topY = current.maxY
                let newFrame = NSRect(x: current.minX, y: topY - totalWindowH, width: panelWidth, height: totalWindowH)
                window.setFrame(newFrame, display: window.isVisible, animate: false)
                if showWindowChrome { window.invalidateShadow() }
            }
        }
    }
}

/// Lightweight 20pt drag strip + macOS-style traffic-light close button rendered via CALayer,
/// avoiding NSThemeFrame / CoreUI / Glass titlebar overhead on macOS 26+.
@MainActor
private final class NativeWindowTitlebarView: FlippedView {
    private let closeButton = WindowCloseDotView()
    private let disabledMinDot = CALayer()
    private let disabledZoomDot = CALayer()

    var closeButtonView: NSView { closeButton }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let dotSize: CGFloat = 12
        let dotY: CGFloat = 6

        closeButton.frame = NSRect(x: 6, y: 2, width: 18, height: 18)
        closeButton.onClose = { [weak self] in
            self?.window?.performClose(nil)
        }
        addSubview(closeButton)

        let mutedFill = NSColor(srgbRed: 0.20, green: 0.21, blue: 0.24, alpha: 0.9).cgColor
        let mutedStroke = NSColor.white.withAlphaComponent(0.06).cgColor
        for (idx, dot) in [disabledMinDot, disabledZoomDot].enumerated() {
            dot.frame = CGRect(x: 29 + CGFloat(idx) * 20, y: dotY, width: dotSize, height: dotSize)
            dot.cornerRadius = dotSize / 2
            dot.backgroundColor = mutedFill
            dot.borderWidth = 0.5
            dot.borderColor = mutedStroke
            layer?.addSublayer(dot)
        }
    }

    func setActive(_ active: Bool) {
        closeButton.setWindowActive(active)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if closeButton.frame.contains(pt) {
            super.mouseDown(with: event)
            return
        }
        window?.performDrag(with: event)
    }
}

@MainActor
private final class WindowCloseDotView: FlippedView {
    var onClose: (() -> Void)?
    private let circleLayer = CALayer()
    private let glyphLayer = CAShapeLayer()
    private var active = true
    private var hovered = false
    private var pressed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilitySubrole(.closeButton)
        setAccessibilityLabel("Close")

        let dotSize: CGFloat = 12
        circleLayer.frame = CGRect(x: 3, y: 4, width: dotSize, height: dotSize)
        circleLayer.cornerRadius = dotSize / 2
        circleLayer.borderWidth = 0.5
        layer?.addSublayer(circleLayer)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 3.6, y: 3.6))
        path.addLine(to: CGPoint(x: 8.4, y: 8.4))
        path.move(to: CGPoint(x: 8.4, y: 3.6))
        path.addLine(to: CGPoint(x: 3.6, y: 8.4))
        glyphLayer.frame = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        glyphLayer.path = path
        glyphLayer.strokeColor = NSColor(srgbRed: 0.30, green: 0.04, blue: 0.02, alpha: 0.85).cgColor
        glyphLayer.lineWidth = 1.25
        glyphLayer.lineCap = .round
        glyphLayer.isHidden = true
        circleLayer.addSublayer(glyphLayer)

        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        updateAppearance()
    }

    func setWindowActive(_ isActive: Bool) {
        guard active != isActive || (!isActive && (hovered || pressed)) else { return }
        if !isActive {
            hovered = false
            pressed = false
        }
        active = isActive
        updateAppearance()
    }

    private func updateAppearance() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if pressed {
            circleLayer.backgroundColor = NSColor(srgbRed: 0.78, green: 0.25, blue: 0.22, alpha: 1).cgColor
            circleLayer.borderColor = NSColor.black.withAlphaComponent(0.25).cgColor
            glyphLayer.isHidden = false
        } else if active || hovered {
            circleLayer.backgroundColor = NSColor(srgbRed: 1.0, green: 0.373, blue: 0.341, alpha: 1).cgColor
            circleLayer.borderColor = NSColor(srgbRed: 0.88, green: 0.28, blue: 0.25, alpha: 0.5).cgColor
            glyphLayer.isHidden = !hovered
        } else {
            circleLayer.backgroundColor = NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 0.95).cgColor
            circleLayer.borderColor = NSColor.white.withAlphaComponent(0.08).cgColor
            glyphLayer.isHidden = true
        }
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        pressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        updateAppearance()
        if inside { onClose?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClose?()
        return true
    }
}

@MainActor
private final class ConditionalScrollView: NSScrollView {
    var isScrollEnabled = false {
        didSet { hasVerticalScroller = isScrollEnabled }
    }

    override func scrollWheel(with event: NSEvent) {
        if isScrollEnabled { super.scrollWheel(with: event) }
    }
}

// MARK: - Header Card

@MainActor
private final class NativeHeaderCard: FieldCardView {
    var onOpenBatterySettings: (() -> Void)?

    private let titleLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 13, weight: .semibold))
    private var codecChip: NSView?
    private var lastCodec: Codec?
    private var untestedButton: ActionBoxView?

    private let batteryButton = ActionBoxView()
    private let batteryIcon = NSImageView()
    private let batteryText = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 13, weight: .medium))
    private var lastBattery: Battery?
    private var lastBatterySupported: Bool?

    private let forecastLabel = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: Theme.nsSecondary, alignment: .right)
    private var earbudsRow: FlippedView?
    private var lastEarbuds: EarbudBattery?

    private var popover: NSPopover?
    private var popoverDetailLabel: NSTextField?
    private var popoverSettingsButton: NSButton?
    private var currentBatteryDetail: String?
    private var currentHasMetricsDevice = false
    private var currentSupported = false
    private var cachedTitleWidth: CGFloat = 0
    private var cachedTitleHeight: CGFloat = 16
    private var cachedBatteryTextWidth: CGFloat = 0
    private var cachedBatteryTextHeight: CGFloat = 16
    private var cachedForecastHeight: CGFloat = 14

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        batteryIcon.imageScaling = .scaleProportionallyDown
        batteryIcon.setAccessibilityElement(false)
        batteryText.setAccessibilityElement(false)
        batteryButton.addSubview(batteryIcon)
        batteryButton.addSubview(batteryText)
        batteryButton.onClick = { [weak self] in self?.toggleBatteryPopover() }

        addSubview(titleLabel)
        addSubview(batteryButton)
        addSubview(forecastLabel)
    }

    func closePopover() {
        popover?.performClose(nil)
    }

    private func toggleBatteryPopover() {
        guard currentSupported else { return }
        if let pop = popover, pop.isShown {
            pop.performClose(nil)
            return
        }
        let pop: NSPopover
        if let existing = popover {
            pop = existing
        } else {
            let created = NSPopover()
            created.behavior = .transient
            created.appearance = NSAppearance(named: .darkAqua)
            let vc = NSViewController()
            let v = FlippedView(frame: NSRect(x: 0, y: 0, width: 230, height: 84))
            let detail = NativeUI.makeLabel("", font: .systemFont(ofSize: 12), color: Theme.nsText, wraps: true, maxLines: 6)
            let btn = NSButton(title: "Battery settings…", target: self, action: #selector(openBatterySettings))
            btn.bezelStyle = .rounded
            v.addSubview(detail)
            v.addSubview(btn)
            vc.view = v
            created.contentViewController = vc
            popover = created
            popoverDetailLabel = detail
            popoverSettingsButton = btn
            pop = created
        }
        updatePopoverContent()
        pop.show(relativeTo: batteryButton.bounds, of: batteryButton, preferredEdge: .maxY)
    }

    private func updatePopoverContent() {
        guard let pop = popover, let detail = popoverDetailLabel, let btn = popoverSettingsButton,
              let container = pop.contentViewController?.view else { return }
        detail.stringValue = currentBatteryDetail ?? "Manage battery learning in Data."
        btn.isEnabled = currentHasMetricsDevice
        let pad: CGFloat = 14
        let w: CGFloat = 230
        let textSz = NativeUI.measureText(detail, maxWidth: w - pad * 2)
        detail.frame = NSRect(x: pad, y: pad, width: w - pad * 2, height: textSz.height)
        btn.sizeToFit()
        let btnY = detail.frame.maxY + 10
        btn.frame = NSRect(x: pad, y: btnY, width: ceil(btn.frame.width), height: ceil(btn.frame.height))
        let totalH = btn.frame.maxY + pad
        container.frame = NSRect(x: 0, y: 0, width: w, height: totalH)
        pop.contentSize = NSSize(width: w, height: totalH)
    }

    @objc private func openBatterySettings() {
        popover?.performClose(nil)
        onOpenBatterySettings?()
    }

    func syncAndLayout(
        width: CGFloat,
        title: String,
        firmware: String?,
        codec: Codec?,
        untested: Bool,
        battery: Battery?,
        earbuds: EarbudBattery?,
        supported: Bool,
        batteryLabel: String?,
        batteryDetail: String?,
        hasConnectedMetricsDevice: Bool
    ) -> CGFloat {
        currentBatteryDetail = batteryDetail
        currentHasMetricsDevice = hasConnectedMetricsDevice
        currentSupported = supported
        if popover?.isShown == true { updatePopoverContent() }

        if NativeUI.setTextIfChanged(titleLabel, title) {
            titleLabel.sizeToFit()
            cachedTitleWidth = ceil(titleLabel.frame.width)
            cachedTitleHeight = ceil(titleLabel.frame.height)
        }
        let nextTip = firmware.map { "Firmware \($0)" }
        if titleLabel.toolTip != nextTip { titleLabel.toolTip = nextTip }

        if lastCodec != codec {
            lastCodec = codec
            codecChip?.removeFromSuperview()
            codecChip = nil
            if let codec {
                let chip = NativeUI.makeChip(codec.name)
                chip.setAccessibilityElement(true)
                chip.setAccessibilityRole(.staticText)
                chip.setAccessibilityLabel("Codec \(codec.name)")
                addSubview(chip)
                codecChip = chip
            }
        }

        if untested {
            if untestedButton == nil {
                let btn = ActionBoxView()
                let chip = NativeUI.makeChip("Untested", color: Theme.nsWarning)
                chip.setAccessibilityElement(false)
                btn.addSubview(chip)
                btn.frame = NSRect(origin: .zero, size: chip.frame.size)
                btn.toolTip = "Not yet tested with this model. Click to report how it works."
                btn.setAccessibilityLabel("Untested model, report support")
                btn.onClick = { NSWorkspace.shared.open(testerFormURL) }
                addSubview(btn)
                untestedButton = btn
            }
            untestedButton?.isHidden = false
        } else {
            untestedButton?.isHidden = true
        }

        let pad = Theme.gutter
        let rowH: CGFloat = 18
        var y = pad
        var rightEdge = width - pad

        if let battery {
            if batteryButton.isHidden { batteryButton.isHidden = false }
            if lastBattery != battery || lastBatterySupported != supported {
                lastBattery = battery
                lastBatterySupported = supported
                batteryButton.setAccessibilityRole(supported ? .button : .staticText)
                let color = NativeUI.batteryColor(battery)
                batteryIcon.image = NativeUI.symbol(NativeUI.batterySymbol(battery), pointSize: 13)
                batteryIcon.contentTintColor = color
                batteryText.stringValue = "\(battery.percent)%"
                batteryText.textColor = color
                batteryText.sizeToFit()
                cachedBatteryTextWidth = ceil(batteryText.frame.width)
                cachedBatteryTextHeight = ceil(batteryText.frame.height)
                batteryButton.setAccessibilityLabel("battery \(battery.percent) percent\(battery.charging ? ", charging" : "")")
            }
            let iconW: CGFloat = 18
            let bw = iconW + 5 + cachedBatteryTextWidth
            NativeUI.setFrameIfChanged(batteryIcon, NSRect(x: 0, y: (rowH - 14) / 2, width: iconW, height: 14))
            NativeUI.setFrameIfChanged(batteryText, NSRect(x: iconW + 5, y: (rowH - cachedBatteryTextHeight) / 2, width: cachedBatteryTextWidth, height: cachedBatteryTextHeight))
            NativeUI.setFrameIfChanged(batteryButton, NSRect(x: rightEdge - bw, y: y, width: bw, height: rowH))
            rightEdge = batteryButton.frame.minX - 8
        } else {
            if !batteryButton.isHidden { batteryButton.isHidden = true }
            lastBattery = nil
        }

        var leftX = pad
        var trailingChipsW: CGFloat = 0
        if let chip = codecChip { trailingChipsW += 8 + chip.frame.width }
        if let ub = untestedButton, !ub.isHidden { trailingChipsW += 8 + ub.frame.width }

        let maxTitleW = max(40, rightEdge - leftX - trailingChipsW)
        let titleW = min(cachedTitleWidth, maxTitleW)
        NativeUI.setFrameIfChanged(titleLabel, NSRect(x: leftX, y: y + (rowH - cachedTitleHeight) / 2, width: titleW, height: cachedTitleHeight))
        leftX += titleW

        if let chip = codecChip {
            leftX += 8
            NativeUI.setFrameIfChanged(chip, NSRect(x: leftX, y: y + (rowH - chip.frame.height) / 2, width: chip.frame.width, height: chip.frame.height))
            leftX += chip.frame.width
        }
        if let ub = untestedButton, !ub.isHidden {
            leftX += 8
            NativeUI.setFrameIfChanged(ub, NSRect(x: leftX, y: y + (rowH - ub.frame.height) / 2, width: ub.frame.width, height: ub.frame.height))
        }
        y += rowH

        if let batteryLabel, !batteryLabel.isEmpty {
            if forecastLabel.isHidden { forecastLabel.isHidden = false }
            if NativeUI.setTextIfChanged(forecastLabel, batteryLabel) {
                forecastLabel.sizeToFit()
                cachedForecastHeight = ceil(forecastLabel.frame.height)
            }
            y += 8
            NativeUI.setFrameIfChanged(forecastLabel, NSRect(x: pad, y: y, width: width - pad * 2, height: cachedForecastHeight))
            y += cachedForecastHeight
        } else {
            if !forecastLabel.isHidden { forecastLabel.isHidden = true }
        }

        if let buds = earbuds {
            let row = earbudsRow ?? {
                let v = FlippedView()
                addSubview(v)
                earbudsRow = v
                return v
            }()
            if row.isHidden { row.isHidden = false }
            if lastEarbuds != buds {
                lastEarbuds = buds
                rebuildEarbuds(in: row, buds: buds, width: width - pad * 2)
            }
            y += 8
            NativeUI.setFrameIfChanged(row, NSRect(x: pad, y: y, width: width - pad * 2, height: 18))
            y += 18
        } else {
            earbudsRow?.isHidden = true
            lastEarbuds = nil
        }

        return y + pad
    }

    private func rebuildEarbuds(in row: FlippedView, buds: EarbudBattery, width: CGFloat) {
        for v in row.subviews { v.removeFromSuperview() }
        var x: CGFloat = 0
        func makeBadge(_ b: Battery, title: String) -> NSView {
            let v = FlippedView()
            let color = NativeUI.batteryColor(b)
            let tl = NativeUI.makeLabel(title, font: .systemFont(ofSize: 11), color: Theme.nsSecondary)
            tl.sizeToFit()
            let iv = NSImageView()
            iv.image = NativeUI.symbol(NativeUI.batterySymbol(b), pointSize: 13)
            iv.contentTintColor = color
            let pct = NativeUI.makeLabel("\(b.percent)%", font: .monospacedSystemFont(ofSize: 13, weight: .medium), color: color)
            pct.sizeToFit()
            tl.frame = NSRect(x: 0, y: 2, width: ceil(tl.frame.width), height: ceil(tl.frame.height))
            iv.frame = NSRect(x: tl.frame.maxX + 5, y: 2, width: 18, height: 14)
            pct.frame = NSRect(x: iv.frame.maxX + 5, y: 1, width: ceil(pct.frame.width), height: ceil(pct.frame.height))
            v.addSubview(tl); v.addSubview(iv); v.addSubview(pct)
            v.frame = NSRect(x: 0, y: 0, width: pct.frame.maxX, height: 18)
            v.setAccessibilityElement(true)
            v.setAccessibilityRole(.staticText)
            v.setAccessibilityLabel("\(title) battery \(b.percent) percent\(b.charging ? ", charging" : "")")
            return v
        }
        if let left = buds.left {
            let b = makeBadge(left, title: "L")
            b.frame.origin = NSPoint(x: x, y: 0)
            row.addSubview(b)
            x = b.frame.maxX + 14
        }
        if let right = buds.right {
            let b = makeBadge(right, title: "R")
            b.frame.origin = NSPoint(x: x, y: 0)
            row.addSubview(b)
        }
        if let c = buds.chargingCase {
            let b = makeBadge(c, title: "Case")
            b.frame.origin = NSPoint(x: max(x, width - b.frame.width), y: 0)
            row.addSubview(b)
        }
    }
}

// MARK: - Scene Strip Card

@MainActor
private final class NativeSceneStripCard: FieldCardView {
    private let controller: SceneController
    private let heading = NativeUI.makeSectionHeader("Scenes")
    private var headingSize: CGSize = .zero
    private let createButton: NativeTextButton
    private let moreButton: NativeTextButton
    private let moreMenu = NSMenu()
    private let trough = FlippedView()
    private var tileViews: [NativeSceneTileView] = []
    private var extraScenes: [ListeningScene] = []

    init(controller: SceneController) {
        self.controller = controller
        self.createButton = NativeTextButton(
            title: "Create a Scene…",
            font: .systemFont(ofSize: 11, weight: .medium),
            color: Theme.nsAccent
        )
        self.moreButton = NativeTextButton(
            title: "More Scenes",
            font: .systemFont(ofSize: 11, weight: .medium),
            color: Theme.nsText,
            symbol: "chevron.down",
            symbolSize: 8.5,
            iconSide: .trailing
        )
        super.init(frame: .zero)

        heading.sizeToFit()
        headingSize = CGSize(width: ceil(heading.frame.width), height: ceil(heading.frame.height))

        createButton.onClick = { [weak self] in self?.openManageScenes() }
        moreButton.onClick = { [weak self] in self?.showMoreMenu() }

        trough.layer?.backgroundColor = Theme.nsGround.cgColor
        trough.layer?.cornerRadius = Theme.radius

        addSubview(heading)
        addSubview(createButton)
        addSubview(moreButton)
        addSubview(trough)
    }

    private func openManageScenes() { controller.manage(.scenes) }

    private func showMoreMenu() {
        moreMenu.removeAllItems()
        let selected = controller.active == nil ? nil : controller.selected
        let busy = controller.busy
        for (idx, scene) in extraScenes.enumerated() {
            let item = NSMenuItem(title: scene.name, action: #selector(pickExtraScene(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = selected == scene.id ? .on : .off
            item.isEnabled = !busy
            moreMenu.addItem(item)
        }
        moreMenu.addItem(.separator())
        let manageItem = NSMenuItem(title: "Manage…", action: #selector(openManageFromMenu), keyEquivalent: "")
        manageItem.target = self
        moreMenu.addItem(manageItem)
        moreMenu.autoenablesItems = false
        moreMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 2), in: moreButton)
    }

    @objc private func openManageFromMenu() { controller.manage(.scenes) }

    @objc private func pickExtraScene(_ sender: NSMenuItem) {
        guard extraScenes.indices.contains(sender.tag) else { return }
        controller.apply(extraScenes[sender.tag])
    }

    func syncAndLayout(width: CGFloat) -> CGFloat {
        let scenes = controller.library.scenes
        var pinned: [ListeningScene] = []
        var extra: [ListeningScene] = []
        pinned.reserveCapacity(min(scenes.count, 3))
        for s in scenes {
            if s.pinned { pinned.append(s) } else { extra.append(s) }
        }
        extraScenes = extra

        let selected = controller.active == nil ? nil : controller.selected
        let applying = controller.applying
        let busy = controller.busy

        let pad = Theme.gutter
        let innerW = width - pad * 2
        var y = pad

        let rowH: CGFloat = 15
        NativeUI.setFrameIfChanged(heading, NSRect(x: pad, y: y + (rowH - headingSize.height) / 2, width: headingSize.width, height: headingSize.height))

        if scenes.isEmpty {
            if createButton.isHidden { createButton.isHidden = false }
            if !moreButton.isHidden { moreButton.isHidden = true }
            let sz = createButton.idealSize
            NativeUI.setFrameIfChanged(createButton, NSRect(x: width - pad - sz.width, y: y + (rowH - sz.height) / 2, width: sz.width, height: sz.height))
        } else if !extra.isEmpty {
            if !createButton.isHidden { createButton.isHidden = true }
            if moreButton.isHidden { moreButton.isHidden = false }
            if let match = extra.first(where: { $0.id == selected }) {
                moreButton.update(title: match.name, symbol: "checkmark", iconSide: .leading)
            } else {
                moreButton.update(title: "More Scenes", symbol: "chevron.down", iconSide: .trailing)
            }
            let sz = moreButton.idealSize
            let mw = min(sz.width, 160)
            NativeUI.setFrameIfChanged(moreButton, NSRect(x: width - pad - mw, y: y + (rowH - sz.height) / 2, width: mw, height: sz.height))
        } else {
            if !createButton.isHidden { createButton.isHidden = true }
            if !moreButton.isHidden { moreButton.isHidden = true }
        }
        y += rowH

        if !pinned.isEmpty {
            if trough.isHidden { trough.isHidden = false }
            while tileViews.count < pinned.count {
                let tv = NativeSceneTileView()
                trough.addSubview(tv)
                tileViews.append(tv)
            }
            while tileViews.count > pinned.count {
                tileViews.removeLast().removeFromSuperview()
            }

            let inset: CGFloat = 3
            let spacing: CGFloat = 3
            let tileW = (innerW - inset * 2 - spacing * CGFloat(pinned.count - 1)) / CGFloat(pinned.count)
            var maxTileH: CGFloat = 52

            for (i, scene) in pinned.enumerated() {
                let h = tileViews[i].configure(
                    scene: scene,
                    confirmed: selected == scene.id,
                    applying: applying == scene.id,
                    busy: busy,
                    width: tileW
                ) { [weak self] in
                    self?.controller.apply(scene)
                }
                maxTileH = max(maxTileH, h)
            }
            for (i, tv) in tileViews.enumerated() {
                let x = inset + CGFloat(i) * (tileW + spacing)
                let rect = NSRect(x: x, y: inset, width: tileW, height: maxTileH)
                if tv.frame != rect {
                    tv.frame = rect
                    tv.layoutContents()
                }
            }
            let troughH = maxTileH + inset * 2
            y += 8
            NativeUI.setFrameIfChanged(trough, NSRect(x: pad, y: y, width: innerW, height: troughH))
            y += troughH
        } else {
            if !trough.isHidden { trough.isHidden = true }
        }

        return y + pad
    }
}

@MainActor
private final class NativeSceneTileView: ActionBoxView {
    private let iconView = SceneIconView(glyph: .focus, size: 22, color: Theme.nsAccent)
    private let titleLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 11, weight: .medium), color: Theme.nsSecondary, alignment: .center, wraps: true, maxLines: 2)
    private var checkImage: NSImageView?
    private var spinner: NSProgressIndicator?

    private var lastScene: ListeningScene?
    private var lastConfirmed: Bool?
    private var lastApplying: Bool?
    private var lastBusy: Bool?
    private var cachedTextHeight: CGFloat = 14

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.cornerRadius = 6
        titleLabel.setAccessibilityElement(false)
        addSubview(iconView)
        addSubview(titleLabel)
    }

    func configure(
        scene: ListeningScene,
        confirmed: Bool,
        applying: Bool,
        busy: Bool,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> CGFloat {
        onClick = action
        let changed = lastScene != scene || lastConfirmed != confirmed || lastApplying != applying || lastBusy != busy
        if changed {
            lastScene = scene
            lastConfirmed = confirmed
            lastApplying = applying
            lastBusy = busy

            isEnabled = !busy
            toolTip = scene.name
            setAccessibilityLabel(scene.name)
            setAccessibilitySelected(confirmed)

            iconView.glyph = scene.glyph
            titleLabel.stringValue = scene.name
            titleLabel.font = .systemFont(ofSize: 11, weight: confirmed ? .semibold : .medium)
            titleLabel.textColor = confirmed ? Theme.nsText : Theme.nsSecondary
            cachedTextHeight = NativeUI.measureText(titleLabel, maxWidth: max(20, width - 8)).height

            layer?.backgroundColor = confirmed ? Theme.nsFieldRaised.cgColor : nil
            layer?.borderWidth = confirmed ? 1 : 0
            layer?.borderColor = confirmed ? Theme.nsAccent.cgColor : nil

            if confirmed {
                if checkImage == nil {
                    let iv = NSImageView()
                    iv.image = NativeUI.symbol("checkmark", pointSize: 10, weight: .bold)
                    iv.contentTintColor = Theme.nsAccent
                    iv.setAccessibilityElement(false)
                    addSubview(iv)
                    checkImage = iv
                }
                checkImage?.isHidden = false
            } else {
                checkImage?.isHidden = true
            }

            if !confirmed && applying {
                if spinner == nil {
                    let s = NSProgressIndicator()
                    s.style = .spinning
                    s.controlSize = .mini
                    addSubview(s)
                    spinner = s
                }
                spinner?.isHidden = false
                spinner?.startAnimation(nil)
            } else {
                spinner?.stopAnimation(nil)
                spinner?.isHidden = true
            }
            if bounds.width > 0 { layoutContents() }
        }
        return max(52, 6 + 22 + 5 + cachedTextHeight + 6)
    }

    func layoutContents() {
        let w = bounds.width
        NativeUI.setFrameIfChanged(iconView, NSRect(x: (w - 22) / 2, y: 6, width: 22, height: 22))
        NativeUI.setFrameIfChanged(titleLabel, NSRect(x: 4, y: 33, width: max(0, w - 8), height: cachedTextHeight))
        if let ci = checkImage {
            NativeUI.setFrameIfChanged(ci, NSRect(x: w - 15, y: 5, width: 10, height: 10))
        }
        if let sp = spinner {
            NativeUI.setFrameIfChanged(sp, NSRect(x: w - 16, y: 4, width: 12, height: 12))
        }
    }
}

// MARK: - Noise Control Card

@MainActor
private final class NativeNoiseCard: FieldCardView {
    private let model: HeadsetModel
    private let heading = NativeUI.makeSectionHeader("Noise control")
    private var headingSize: CGSize = .zero
    private let trough = FlippedView()
    private let highlightLayer = CALayer()
    private var modeButtons: [ActionBoxView] = []
    private var modeIcons: [NSImageView] = []
    private var modeLabels: [NSTextField] = []
    private var modeLabelHeights: [CGFloat] = []
    private let modes: [(NoiseMode, String, String, String)] = [
        (.off, "Off", "circle.slash", "Noise control off"),
        (.noiseCancelling, "Cancel", "waveform.slash", "Noise cancelling"),
        (.ambient, "Ambient", "ear", "Ambient sound"),
    ]

    // Lazy ambient controls: zero allocation in default (Noise Cancelling) mode!
    private var ambientContainer: FlippedView?
    private var slider: NativeAmbientSlider?
    private var levelLabel: NSTextField?
    private var voiceLabel: NSTextField?
    private var voiceLabelSize: CGSize = .zero
    private var voiceSwitch: NativeToggleSwitch?

    private var currentNoise = NoiseControl(mode: .noiseCancelling, ambientLevel: 10)
    private var lastControlRevision = -1
    private var lastMode: NoiseMode?
    private var lastDisabled: Bool?
    private var level: Double = 10
    private var dragging = false
    private var sendTask: Task<Void, Never>?

    init(model: HeadsetModel) {
        self.model = model
        super.init(frame: .zero)

        heading.sizeToFit()
        headingSize = CGSize(width: ceil(heading.frame.width), height: ceil(heading.frame.height))

        trough.layer?.backgroundColor = Theme.nsGround.cgColor
        trough.layer?.cornerRadius = Theme.radius - 1

        highlightLayer.backgroundColor = Theme.nsFieldRaised.cgColor
        highlightLayer.cornerRadius = Theme.radius - 3
        trough.layer?.addSublayer(highlightLayer)

        for entry in modes {
            let btn = ActionBoxView()
            btn.setAccessibilityLabel(entry.3)
            let iv = NSImageView()
            iv.image = NativeUI.symbol(entry.2, pointSize: 14)
            iv.imageScaling = .scaleProportionallyDown
            iv.setAccessibilityElement(false)
            let lbl = NativeUI.makeLabel(entry.1, font: .systemFont(ofSize: 11), color: Theme.nsSecondary, alignment: .center)
            lbl.setAccessibilityElement(false)
            lbl.sizeToFit()
            btn.addSubview(iv)
            btn.addSubview(lbl)
            btn.onClick = { [weak self] in self?.selectMode(entry.0) }
            trough.addSubview(btn)
            modeButtons.append(btn)
            modeIcons.append(iv)
            modeLabels.append(lbl)
            modeLabelHeights.append(ceil(lbl.frame.height))
        }

        addSubview(heading)
        addSubview(trough)
    }

    private func ensureAmbientControls() -> FlippedView {
        if let existing = ambientContainer { return existing }
        let container = FlippedView()
        let sl = NativeAmbientSlider()
        sl.onDragChange = { [weak self] v in
            guard let self else { return }
            self.dragging = true
            self.sendTask?.cancel()
            self.sendTask = nil
            self.level = v
            self.levelLabel?.stringValue = "\(min(max(Int(v.rounded()), 1), 20))"
        }
        sl.onDragEnd = { [weak self] rounded in
            guard let self else { return }
            self.dragging = false
            self.sendTask?.cancel()
            self.sendTask = nil
            self.level = Double(rounded)
            self.levelLabel?.stringValue = "\(rounded)"
            self.send(level: rounded)
        }
        sl.onStepChange = { [weak self] rounded in
            guard let self else { return }
            self.dragging = false
            self.level = Double(rounded)
            self.levelLabel?.stringValue = "\(rounded)"
            self.scheduleSend(level: rounded)
        }

        let lvl = NativeUI.makeLabel("10", font: .monospacedSystemFont(ofSize: 13, weight: .medium), alignment: .right)
        lvl.setAccessibilityElement(false)

        let vl = NativeUI.makeLabel("Focus on Voice", font: .systemFont(ofSize: 12))
        vl.sizeToFit()
        voiceLabelSize = CGSize(width: ceil(vl.frame.width), height: ceil(vl.frame.height))

        let vs = NativeToggleSwitch(accessibilityLabel: "Focus on Voice")
        vs.onToggle = { [weak self] nextOn in
            guard let self else { return }
            var next = self.currentNoise
            next.focusOnVoice = nextOn
            self.model.setNoise(next)
        }

        container.addSubview(sl)
        container.addSubview(lvl)
        container.addSubview(vl)
        container.addSubview(vs)
        addSubview(container)

        ambientContainer = container
        slider = sl
        levelLabel = lvl
        voiceLabel = vl
        voiceSwitch = vs
        return container
    }

    func cancelPendingSend() {
        sendTask?.cancel()
        sendTask = nil
        dragging = false
        level = Double(currentNoise.ambientLevel)
        slider?.cancelDrag(restoring: level)
        levelLabel?.stringValue = String(currentNoise.ambientLevel)
    }

    private func selectMode(_ mode: NoiseMode) {
        guard currentNoise.mode != mode else { return }
        var next = currentNoise
        next.mode = mode
        if mode == .ambient { next.focusOnVoice = model.lastFocusOnVoice }
        model.setNoise(next)
    }

    private func scheduleSend(level target: Int) {
        sendTask?.cancel()
        guard let current = model.state.noise, current.mode == .ambient, target != current.ambientLevel else {
            sendTask = nil
            return
        }
        sendTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.sendTask = nil
            self.level = Double(target)
            self.slider?.setValue(self.level)
            self.send(level: target)
        }
    }

    private func send(level: Int) {
        guard var next = model.state.noise, next.mode == .ambient else { return }
        next.ambientLevel = level
        if next != model.state.noise { model.setNoise(next) }
    }

    func syncAndLayout(width: CGFloat, noise: NoiseControl, controlRevision: Int, disabled: Bool) -> CGFloat {
        let revisionChanged = lastControlRevision != controlRevision
        let modeChanged = lastMode != nil && lastMode != noise.mode
        let firstRender = lastMode == nil
        currentNoise = noise
        lastControlRevision = controlRevision

        if revisionChanged || modeChanged {
            cancelPendingSend()
            level = Double(noise.ambientLevel)
        } else if !dragging && sendTask == nil {
            level = Double(noise.ambientLevel)
        }

        let animateHighlight = modeChanged && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastMode = noise.mode

        let pad = Theme.gutter
        let innerW = width - pad * 2
        var y = pad

        NativeUI.setFrameIfChanged(heading, NSRect(x: pad, y: y, width: headingSize.width, height: headingSize.height))
        y += headingSize.height + Theme.rowGap

        let segH: CGFloat = 46
        let inset: CGFloat = 2
        let spacing: CGFloat = 2
        let btnW = (innerW - inset * 2 - spacing * 2) / 3
        let btnH = segH - inset * 2
        NativeUI.setFrameIfChanged(trough, NSRect(x: pad, y: y, width: innerW, height: segH))

        var selectedFrame = CGRect.zero
        for (i, entry) in modes.enumerated() {
            let selected = noise.mode == entry.0
            let bx = inset + CGFloat(i) * (btnW + spacing)
            let rect = NSRect(x: bx, y: inset, width: btnW, height: btnH)
            NativeUI.setFrameIfChanged(modeButtons[i], rect)
            modeButtons[i].isEnabled = !disabled
            modeButtons[i].isSelectedState = selected
            if selected { selectedFrame = rect }

            if firstRender || modeChanged {
                modeIcons[i].contentTintColor = selected ? Theme.nsAccent : Theme.nsSecondary
                modeLabels[i].font = .systemFont(ofSize: 11, weight: selected ? .semibold : .regular)
                modeLabels[i].textColor = selected ? Theme.nsText : Theme.nsSecondary
            }
            NativeUI.setFrameIfChanged(modeIcons[i], NSRect(x: (btnW - 18) / 2, y: 7, width: 18, height: 16))
            NativeUI.setFrameIfChanged(modeLabels[i], NSRect(x: 0, y: 26, width: btnW, height: modeLabelHeights[i]))
        }

        if highlightLayer.frame != selectedFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(!animateHighlight)
            if animateHighlight { CATransaction.setAnimationDuration(0.18) }
            highlightLayer.frame = selectedFrame
            CATransaction.commit()
        }

        y += segH

        if noise.mode == .ambient {
            let container = ensureAmbientControls()
            if container.isHidden { container.isHidden = false }
            y += Theme.rowGap

            let rounded = Int(level.rounded())
            if !dragging { slider?.setValue(level) }
            slider?.isEnabled = !disabled
            if let ll = levelLabel { _ = NativeUI.setTextIfChanged(ll, "\(rounded)") }

            voiceSwitch?.setOn(noise.focusOnVoice, animated: !firstRender && !modeChanged && !revisionChanged)
            voiceSwitch?.isEnabled = !disabled

            let sliderRowH: CGFloat = 20
            let readoutW: CGFloat = 22
            if let sl = slider {
                NativeUI.setFrameIfChanged(sl, NSRect(x: 0, y: 0, width: innerW - readoutW - 10, height: sliderRowH))
            }
            if let ll = levelLabel {
                NativeUI.setFrameIfChanged(ll, NSRect(x: innerW - readoutW, y: 2, width: readoutW, height: 16))
            }

            let voiceY = sliderRowH + Theme.rowGap
            if let vl = voiceLabel {
                NativeUI.setFrameIfChanged(vl, NSRect(x: 0, y: voiceY + (Theme.rowHeight - voiceLabelSize.height) / 2, width: voiceLabelSize.width, height: voiceLabelSize.height))
            }
            if let vs = voiceSwitch {
                let sz = NativeToggleSwitch.switchSize
                NativeUI.setFrameIfChanged(vs, NSRect(x: innerW - sz.width, y: voiceY + (Theme.rowHeight - sz.height) / 2, width: sz.width, height: sz.height))
            }

            let ambH = voiceY + Theme.rowHeight
            NativeUI.setFrameIfChanged(container, NSRect(x: pad, y: y, width: innerW, height: ambH))
            y += ambH
        } else {
            ambientContainer?.isHidden = true
        }

        if lastDisabled != disabled {
            lastDisabled = disabled
            alphaValue = disabled ? 0.65 : 1.0
        }
        return y + pad
    }
}

// MARK: - Equalizer Card

@MainActor
private final class NativeEqualizerCard: FieldCardView {
    private let model: HeadsetModel
    private let heading = NativeUI.makeSectionHeader("Equalizer")
    private var headingSize: CGSize = .zero
    private let presetButton: NativeTextButton
    private let presetMenu = NSMenu()
    private let graph = NativeEqualizerGraphView()

    private var presets: [EqualizerPreset] = []
    private var currentPresetCode: UInt8 = 0
    private var lastDisabled: Bool?

    init(model: HeadsetModel) {
        self.model = model
        self.presetButton = NativeTextButton(
            title: "",
            font: .systemFont(ofSize: 12, weight: .medium),
            color: Theme.nsText,
            symbol: "chevron.down",
            symbolSize: 8.5,
            iconSide: .trailing
        )
        super.init(frame: .zero)

        heading.sizeToFit()
        headingSize = CGSize(width: ceil(heading.frame.width), height: ceil(heading.frame.height))
        presetButton.onClick = { [weak self] in self?.openPresetMenu() }
        graph.onCommit = { [weak self] bands in self?.model.setCurve(bands) }

        addSubview(heading)
        addSubview(presetButton)
        addSubview(graph)
    }

    func dropPendingEdit() { graph.dropPendingEdit() }

    private func openPresetMenu() {
        presetMenu.removeAllItems()
        for (i, preset) in presets.enumerated() {
            let item = NSMenuItem(title: preset.name, action: #selector(pickPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = preset.code == currentPresetCode ? .on : .off
            presetMenu.addItem(item)
        }
        presetMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: presetButton.bounds.height + 2), in: presetButton)
    }

    @objc private func pickPreset(_ sender: NSMenuItem) {
        guard presets.indices.contains(sender.tag) else { return }
        model.selectPreset(presets[sender.tag].code)
    }

    func syncAndLayout(
        width: CGFloat,
        setting: EqualizerSetting,
        capability: EqualizerCapability?,
        bandFrequencies: [Int]?,
        layout: DeviceProfile.EqualizerLayout?,
        presetSelections: Int,
        controlRevision: Int,
        disabled: Bool
    ) -> CGFloat {
        presets = capability?.presets ?? []
        currentPresetCode = setting.preset
        let current = presets.first { $0.code == setting.preset } ?? EqualizerPreset(code: setting.preset)
        let labels = layout == .clearBassSixBand
            ? Equalizer.clearBassLabels : (bandFrequencies ?? []).map(Equalizer.label)

        presetButton.update(title: current.name, symbol: "chevron.down", iconSide: .trailing)
        presetButton.isEnabled = !disabled
        presetButton.setAccessibilityLabel("Equalizer preset, \(current.name)")

        let pad = Theme.gutter
        let innerW = width - pad * 2
        var y = pad

        let pSz = presetButton.idealSize
        let rowH = max(headingSize.height, pSz.height, 16)
        NativeUI.setFrameIfChanged(heading, NSRect(x: pad, y: y + (rowH - headingSize.height) / 2, width: headingSize.width, height: headingSize.height))
        NativeUI.setFrameIfChanged(presetButton, NSRect(x: width - pad - pSz.width, y: y + (rowH - pSz.height) / 2, width: pSz.width, height: pSz.height))
        y += rowH

        if let layout, setting.bands.count == layout.bandCount, labels.count == layout.bandCount {
            if graph.isHidden { graph.isHidden = false }
            graph.isEnabled = !disabled
            y += Theme.rowGap
            NativeUI.setFrameIfChanged(graph, NSRect(x: pad, y: y, width: innerW, height: graph.totalHeight))
            graph.update(
                bands: setting.bands,
                preset: setting.preset,
                presetSelections: presetSelections,
                labels: labels,
                range: capability?.center ?? Int(layout.maxLevel) / 2,
                controlRevision: controlRevision
            )
            y += graph.totalHeight
        } else {
            if !graph.isHidden { graph.isHidden = true }
        }

        if lastDisabled != disabled {
            lastDisabled = disabled
            alphaValue = disabled ? 0.65 : 1.0
        }
        return y + pad
    }
}

// MARK: - DSEE Card

@MainActor
private final class NativeDSEECard: FieldCardView {
    private let model: HeadsetModel
    private let titleLabel = NativeUI.makeLabel("DSEE Extreme", font: .systemFont(ofSize: 12))
    private var titleSize: CGSize = .zero
    private let toggle = NativeToggleSwitch(accessibilityLabel: "DSEE Extreme")
    private var lastDisabled: Bool?

    init(model: HeadsetModel) {
        self.model = model
        super.init(frame: .zero)
        titleLabel.sizeToFit()
        titleSize = CGSize(width: ceil(titleLabel.frame.width), height: ceil(titleLabel.frame.height))
        toggle.onToggle = { [weak self] nextOn in self?.model.setDSEE(nextOn) }
        addSubview(titleLabel)
        addSubview(toggle)
    }

    func syncAndLayout(width: CGFloat, isOn: Bool, disabled: Bool) -> CGFloat {
        toggle.setOn(isOn, animated: false)
        toggle.isEnabled = !disabled
        if lastDisabled != disabled {
            lastDisabled = disabled
            alphaValue = disabled ? 0.65 : 1.0
        }

        let pad = Theme.gutter
        let sz = NativeToggleSwitch.switchSize
        NativeUI.setFrameIfChanged(titleLabel, NSRect(x: pad, y: pad + (Theme.rowHeight - titleSize.height) / 2, width: titleSize.width, height: titleSize.height))
        NativeUI.setFrameIfChanged(toggle, NSRect(x: width - pad - sz.width, y: pad + (Theme.rowHeight - sz.height) / 2, width: sz.width, height: sz.height))
        return pad * 2 + Theme.rowHeight
    }
}

// MARK: - Unavailable & Not Supported Cards

@MainActor
private final class NativeUnavailableCard: FieldCardView {
    private let model: HeadsetModel
    private let iconView = NSImageView()
    private let statusLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 12), color: Theme.nsText, wraps: true, maxLines: 5)
    private let retryButton: NativeTextButton

    init(model: HeadsetModel) {
        self.model = model
        self.retryButton = NativeTextButton(title: "Try again", font: .systemFont(ofSize: 11, weight: .medium), color: Theme.nsText)
        super.init(frame: .zero)
        iconView.image = NativeUI.symbol(Symbols.headphones(connected: false), pointSize: 13)
        iconView.contentTintColor = Theme.nsSecondary
        iconView.setAccessibilityElement(false)

        retryButton.layer?.backgroundColor = Theme.nsFieldRaised.cgColor
        retryButton.layer?.cornerRadius = 5
        retryButton.layer?.borderWidth = 1
        retryButton.layer?.borderColor = Theme.nsRule.cgColor
        retryButton.contentInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        retryButton.update(title: "Try again")
        retryButton.onClick = { [weak self] in self?.model.connect() }

        addSubview(iconView)
        addSubview(statusLabel)
        addSubview(retryButton)
    }

    func syncAndLayout(width: CGFloat, connection: HeadsetModel.Connection) -> CGFloat {
        let text: String
        switch connection {
        case .idle, .connecting: text = "Connecting…"
        case .connected, .notSupported: text = ""
        case .unavailable(let reason): text = reason
        }
        _ = NativeUI.setTextIfChanged(statusLabel, text)
        let showRetry = connection != .connecting
        if retryButton.isHidden != !showRetry { retryButton.isHidden = !showRetry }

        let pad = Theme.gutter
        let iconW: CGFloat = 16
        let textX = pad + iconW + 8
        let textW = width - textX - pad
        let textSz = NativeUI.measureText(statusLabel, maxWidth: textW)
        NativeUI.setFrameIfChanged(iconView, NSRect(x: pad, y: pad + 1, width: iconW, height: 15))
        NativeUI.setFrameIfChanged(statusLabel, NSRect(x: textX, y: pad, width: textW, height: max(15, textSz.height)))

        var y = statusLabel.frame.maxY
        if showRetry {
            y += Theme.rowGap
            let rSz = retryButton.idealSize
            NativeUI.setFrameIfChanged(retryButton, NSRect(x: pad, y: y, width: rSz.width, height: rSz.height))
            y = retryButton.frame.maxY
        }
        return y + pad
    }
}

@MainActor
private final class NativeNotSupportedCard: FieldCardView {
    private let model: HeadsetModel
    private let iconView = NSImageView()
    private let titleLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 12, weight: .medium), color: Theme.nsText, wraps: true, maxLines: 2)
    private let bodyLabel = NativeUI.makeLabel("At the moment, support is verified for the WH-1000XM6.", font: .systemFont(ofSize: 11), color: Theme.nsSecondary, wraps: true, maxLines: 3)
    private let helpButton: NativeTextButton
    private let retryButton: NativeTextButton

    init(model: HeadsetModel) {
        self.model = model
        self.helpButton = NativeTextButton(title: "Help test it", font: .systemFont(ofSize: 11), color: Theme.nsAccent)
        self.retryButton = NativeTextButton(title: "Try again", font: .systemFont(ofSize: 11, weight: .medium), color: Theme.nsText)
        super.init(frame: .zero)
        iconView.image = NativeUI.symbol("headphones", pointSize: 13)
        iconView.contentTintColor = Theme.nsSecondary
        iconView.setAccessibilityElement(false)

        helpButton.onClick = { NSWorkspace.shared.open(testerFormURL) }

        retryButton.layer?.backgroundColor = Theme.nsFieldRaised.cgColor
        retryButton.layer?.cornerRadius = 5
        retryButton.layer?.borderWidth = 1
        retryButton.layer?.borderColor = Theme.nsRule.cgColor
        retryButton.contentInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        retryButton.update(title: "Try again")
        retryButton.onClick = { [weak self] in self?.model.connect() }

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(bodyLabel)
        addSubview(helpButton)
        addSubview(retryButton)
    }

    func syncAndLayout(width: CGFloat, name: String) -> CGFloat {
        _ = NativeUI.setTextIfChanged(titleLabel, "\(name) isn't supported yet")
        let pad = Theme.gutter
        let iconW: CGFloat = 16
        let textX = pad + iconW + 8
        let textW = width - textX - pad

        NativeUI.setFrameIfChanged(iconView, NSRect(x: pad, y: pad + 1, width: iconW, height: 15))
        let titleSz = NativeUI.measureText(titleLabel, maxWidth: textW)
        NativeUI.setFrameIfChanged(titleLabel, NSRect(x: textX, y: pad, width: textW, height: titleSz.height))
        let bodySz = NativeUI.measureText(bodyLabel, maxWidth: textW)
        NativeUI.setFrameIfChanged(bodyLabel, NSRect(x: textX, y: titleLabel.frame.maxY + 3, width: textW, height: bodySz.height))

        let rowY = bodyLabel.frame.maxY + Theme.rowGap
        let hSz = helpButton.idealSize
        let rSz = retryButton.idealSize
        let rowH = max(hSz.height, rSz.height)
        NativeUI.setFrameIfChanged(helpButton, NSRect(x: pad, y: rowY + (rowH - hSz.height) / 2, width: hSz.width, height: hSz.height))
        NativeUI.setFrameIfChanged(retryButton, NSRect(x: width - pad - rSz.width, y: rowY + (rowH - rSz.height) / 2, width: rSz.width, height: rSz.height))
        return rowY + rowH + pad
    }
}

// MARK: - Issue Banner, Aux Row & Footer

@MainActor
private final class NativeIssueBanner: FlippedView {
    private let controller: SceneController
    private let label = NativeUI.makeLabel("", font: .systemFont(ofSize: 11), color: Theme.nsWarning, wraps: true, maxLines: 4)
    private let dismissButton: NativeTextButton

    init(controller: SceneController) {
        self.controller = controller
        self.dismissButton = NativeTextButton(title: "Dismiss", font: .systemFont(ofSize: 11), color: Theme.nsAccent)
        super.init(frame: .zero)
        dismissButton.onClick = { [weak self] in self?.controller.dismissIssue() }
        addSubview(label)
        addSubview(dismissButton)
    }

    func syncAndLayout(width: CGFloat, issue: String, canDismiss: Bool) -> CGFloat {
        _ = NativeUI.setTextIfChanged(label, issue)
        if dismissButton.isHidden != !canDismiss { dismissButton.isHidden = !canDismiss }
        var textW = width
        let dSz = dismissButton.idealSize
        if canDismiss {
            textW = max(60, width - dSz.width - 8)
            NativeUI.setFrameIfChanged(dismissButton, NSRect(x: width - dSz.width, y: 0, width: dSz.width, height: dSz.height))
        }
        let sz = NativeUI.measureText(label, maxWidth: textW)
        NativeUI.setFrameIfChanged(label, NSRect(x: 0, y: 0, width: textW, height: sz.height))
        return max(sz.height, canDismiss ? dSz.height : 0)
    }
}

@MainActor
private final class NativeAuxRow: FlippedView {
    private let controller: SceneController
    private let historyButton: NativeTextButton
    private let manageBox = ActionBoxView()
    private let manageIcon = NSImageView()
    private let manageLabel = NativeUI.makeLabel("Manage", font: .systemFont(ofSize: 11, weight: .medium), color: Theme.nsAccent)
    private var manageLabelSize: CGSize = .zero

    init(controller: SceneController) {
        self.controller = controller
        self.historyButton = NativeTextButton(
            title: "History",
            font: .systemFont(ofSize: 11, weight: .medium),
            color: Theme.nsAccent,
            symbol: "chart.bar",
            symbolSize: 11,
            iconSide: .leading
        )
        super.init(frame: .zero)

        historyButton.onClick = { [weak self] in self?.controller.showHistory = true }

        manageBox.layer?.backgroundColor = Theme.nsFieldRaised.cgColor
        manageBox.layer?.cornerRadius = 7
        manageBox.layer?.borderWidth = 1
        manageBox.layer?.borderColor = Theme.nsRule.cgColor
        manageBox.toolTip = "Manage Scenes, shortcuts, overlay and data"
        manageBox.setAccessibilityLabel("Manage")
        manageBox.onClick = { [weak self] in self?.controller.manage() }

        manageIcon.image = NativeUI.symbol("slider.horizontal.3", pointSize: 11, weight: .medium)
        manageIcon.contentTintColor = Theme.nsAccent
        manageIcon.setAccessibilityElement(false)
        manageLabel.setAccessibilityElement(false)
        manageLabel.sizeToFit()
        manageLabelSize = CGSize(width: ceil(manageLabel.frame.width), height: ceil(manageLabel.frame.height))
        manageBox.addSubview(manageIcon)
        manageBox.addSubview(manageLabel)

        addSubview(historyButton)
        addSubview(manageBox)
    }

    func syncAndLayout(width: CGFloat) -> CGFloat {
        let h: CGFloat = 28
        if !controller.showHistory {
            if historyButton.isHidden { historyButton.isHidden = false }
            let today = controller.metrics.todayLabel
            let title = today.isEmpty ? "History" : "History · \(today)"
            historyButton.update(title: title, symbol: "chart.bar", iconSide: .leading)
            let sz = historyButton.idealSize
            NativeUI.setFrameIfChanged(historyButton, NSRect(x: 4, y: (h - sz.height) / 2, width: sz.width, height: sz.height))
        } else {
            if !historyButton.isHidden { historyButton.isHidden = true }
        }

        let iconW: CGFloat = 13
        let boxW = 10 + iconW + 5 + manageLabelSize.width + 10
        NativeUI.setFrameIfChanged(manageBox, NSRect(x: width - 4 - boxW, y: 0, width: boxW, height: h))
        NativeUI.setFrameIfChanged(manageIcon, NSRect(x: 10, y: (h - 13) / 2, width: iconW, height: 13))
        NativeUI.setFrameIfChanged(manageLabel, NSRect(x: 10 + iconW + 5, y: (h - manageLabelSize.height) / 2, width: manageLabelSize.width, height: manageLabelSize.height))
        return h
    }
}

@MainActor
private final class NativeFooterView: FlippedView {
    private let model: HeadsetModel
    private let loginItem: LoginItem
    private let updates: UpdateController?
    private let showUpdatesButton: Bool
    private let sample: Bool

    private var messageLabel: NSTextField?
    private let loginCheckbox = NativeCheckboxView(title: "Open at login")
    private var allowButton: NativeTextButton?
    private var updatesButton: NativeTextButton?
    private let quitButton: NativeTextButton

    init(
        model: HeadsetModel,
        loginItem: LoginItem,
        updates: UpdateController?,
        showUpdatesButton: Bool,
        sample: Bool
    ) {
        self.model = model
        self.loginItem = loginItem
        self.updates = updates
        self.showUpdatesButton = showUpdatesButton
        self.sample = sample
        self.quitButton = NativeTextButton(title: "Quit", font: .systemFont(ofSize: 11), color: Theme.nsSecondary)
        super.init(frame: .zero)

        loginCheckbox.isEnabled = !sample
        loginCheckbox.onToggle = { [weak self] enabled in self?.loginItem.set(enabled) }

        if updates != nil || showUpdatesButton {
            let ub = NativeTextButton(title: "Updates…", font: .systemFont(ofSize: 11), color: Theme.nsSecondary)
            ub.onClick = { [weak self] in self?.updates?.check() }
            addSubview(ub)
            updatesButton = ub
        }

        quitButton.onClick = { NSApplication.shared.terminate(nil) }

        addSubview(loginCheckbox)
        addSubview(quitButton)
    }

    func syncAndLayout(width: CGFloat) -> CGFloat {
        let insetX: CGFloat = 4
        let availW = width - insetX * 2
        var y: CGFloat = 0

        if let msg = model.message ?? loginItem.error {
            let ml = messageLabel ?? {
                let l = NativeUI.makeLabel("", font: .systemFont(ofSize: 11), color: Theme.nsWarning, wraps: true, maxLines: 2)
                addSubview(l)
                messageLabel = l
                return l
            }()
            if ml.isHidden { ml.isHidden = false }
            _ = NativeUI.setTextIfChanged(ml, msg)
            let sz = NativeUI.measureText(ml, maxWidth: availW)
            NativeUI.setFrameIfChanged(ml, NSRect(x: insetX, y: y, width: availW, height: sz.height))
            y += sz.height + 6
        } else {
            messageLabel?.isHidden = true
        }

        loginCheckbox.setChecked(loginItem.isEnabled)
        let showAllow = loginItem.needsApproval && !sample
        if showAllow {
            let ab = allowButton ?? {
                let b = NativeTextButton(title: "Allow in Settings", font: .systemFont(ofSize: 11), color: Theme.nsAccent)
                b.onClick = { [weak self] in self?.loginItem.openSettings() }
                addSubview(b)
                allowButton = b
                return b
            }()
            if ab.isHidden { ab.isHidden = false }
        } else {
            allowButton?.isHidden = true
        }

        if let ub = updatesButton {
            let available = updates?.updateAvailable ?? false
            ub.update(
                title: available ? "Update available" : "Updates…",
                font: .systemFont(ofSize: 11, weight: available ? .semibold : .regular),
                color: available ? Theme.nsAccent : Theme.nsSecondary
            )
            let tip = available
                ? "A new version of Muffle is ready to install"
                : "Muffle \(PanelView.appVersion). Check for updates"
            if ub.toolTip != tip { ub.toolTip = tip }
        }

        let cbSz = loginCheckbox.idealSize
        let abSz = (showAllow ? allowButton?.idealSize : nil) ?? .zero
        let ubSz = updatesButton?.idealSize ?? .zero
        let qSz = quitButton.idealSize

        let leftW = cbSz.width + (showAllow ? 8 + abSz.width : 0)
        let leftH = max(cbSz.height, showAllow ? abSz.height : 0)
        let rightW = (updatesButton != nil ? ubSz.width + 8 : 0) + qSz.width
        let rightH = max(updatesButton != nil ? ubSz.height : 0, qSz.height)

        if leftW + 6 + rightW <= availW {
            let rowH = max(leftH, rightH)
            NativeUI.setFrameIfChanged(loginCheckbox, NSRect(x: insetX, y: y + (rowH - cbSz.height) / 2, width: cbSz.width, height: cbSz.height))
            if showAllow, let ab = allowButton {
                NativeUI.setFrameIfChanged(ab, NSRect(x: loginCheckbox.frame.maxX + 8, y: y + (rowH - abSz.height) / 2, width: abSz.width, height: abSz.height))
            }
            NativeUI.setFrameIfChanged(quitButton, NSRect(x: insetX + availW - qSz.width, y: y + (rowH - qSz.height) / 2, width: qSz.width, height: qSz.height))
            if let ub = updatesButton {
                NativeUI.setFrameIfChanged(ub, NSRect(x: quitButton.frame.minX - 8 - ubSz.width, y: y + (rowH - ubSz.height) / 2, width: ubSz.width, height: ubSz.height))
            }
            y += rowH
        } else {
            NativeUI.setFrameIfChanged(loginCheckbox, NSRect(x: insetX, y: y + (leftH - cbSz.height) / 2, width: cbSz.width, height: cbSz.height))
            if showAllow, let ab = allowButton {
                NativeUI.setFrameIfChanged(ab, NSRect(x: loginCheckbox.frame.maxX + 8, y: y + (leftH - abSz.height) / 2, width: abSz.width, height: abSz.height))
            }
            y += leftH + 5
            var rx = insetX
            if let ub = updatesButton {
                NativeUI.setFrameIfChanged(ub, NSRect(x: rx, y: y + (rightH - ubSz.height) / 2, width: ubSz.width, height: ubSz.height))
                rx = ub.frame.maxX + 8
            }
            NativeUI.setFrameIfChanged(quitButton, NSRect(x: rx, y: y + (rightH - qSz.height) / 2, width: qSz.width, height: qSz.height))
            y += rightH
        }
        return y
    }
}
