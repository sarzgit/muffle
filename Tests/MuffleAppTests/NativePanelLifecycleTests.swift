import AppKit
@testable import MuffleApp
@testable import MuffleLink
import MuffleWire
import Testing

@MainActor
@Suite("Native panel window and disconnected lifecycle")
struct NativePanelLifecycleTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test("Borderless PanelWindow accepts key/main focus and closes via close button, Esc, Cmd+W, and performClose")
    func panelWindowChromeAndCloseActions() throws {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        let size = PanelSize()
        let vc = NativePanelViewController(
            size: size,
            model: model,
            loginItem: .offline(),
            controller: controller,
            showWindowChrome: true
        )
        _ = vc.view

        let window = PanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: vc.fittedWindowHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = vc
        defer { window.close() }

        #expect(window.canBecomeKey)
        #expect(window.canBecomeMain)

        let closeButton = try #require(vc.closeButtonForTesting)
        #expect(closeButton.accessibilityRole() == .button)
        #expect(closeButton.accessibilitySubrole() == .closeButton)
        #expect(closeButton.accessibilityLabel() == "Close")

        // Close via accessibility press on the custom close button
        window.orderFront(nil)
        #expect(window.isVisible)
        #expect(closeButton.accessibilityPerformPress())
        #expect(!window.isVisible)

        // Close via Esc (cancelOperation)
        window.orderFront(nil)
        #expect(window.isVisible)
        window.cancelOperation(nil)
        #expect(!window.isVisible)

        // Close via performClose
        window.orderFront(nil)
        #expect(window.isVisible)
        window.performClose(nil)
        #expect(!window.isVisible)

        // Close via Cmd+W key equivalent
        window.orderFront(nil)
        #expect(window.isVisible)
        let cmdW = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: 13
        ))
        #expect(window.performKeyEquivalent(with: cmdW))
        #expect(!window.isVisible)
    }

    @Test("Cold-disconnected mounts zero connected cards, and connected -> disconnected releases them cleanly")
    func coldDisconnectedAndDisconnectTeardownLifecycle() async throws {
        @MainActor
        final class OpenerState {
            var shouldConnect = false
            var activeHeadset: SampleHeadset?
        }
        let openerState = OpenerState()
        let model = HeadsetModel(opener: {
            guard openerState.shouldConnect else { throw HeadsetError.noHeadphones }
            let h = SampleHeadset(variant: "default")
            openerState.activeHeadset = h
            return h
        })
        let controller = SceneController(model: model, sample: true)
        controller.overlay = false
        controller.start()
        defer { controller.stop() }

        model.connect()
        try await settled {
            if case .unavailable = model.connection { return true }
            return false
        }

        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let vc = NativePanelViewController(
            size: size,
            model: model,
            loginItem: .offline(),
            controller: controller,
            showWindowChrome: true
        )
        let disconnectedSize = vc.layoutForSnapshot()
        #expect(disconnectedSize.width == 320)
        #expect(vc.fittedWindowHeight >= 80 && vc.fittedWindowHeight < 400)
        #expect(!vc.hasMountedConnectedCards)

        // Exercise the actual disconnected panel's keyboard action.
        openerState.shouldConnect = true
        let retry = try #require(vc.snapshotContentView.subviews.flatMap(\.subviews).first {
            $0.accessibilityLabel() == "Try again"
        })
        try #require(retry.accessibilityPerformPress())
        try await settled { model.isConnected }
        let connectedSize = vc.layoutForSnapshot()
        #expect(connectedSize.width == 320)
        #expect(vc.fittedWindowHeight > 400)
        #expect(vc.hasMountedConnectedCards)

        // Transition connected -> disconnected: connected cards must be released, not left hidden in memory
        openerState.shouldConnect = false
        openerState.activeHeadset?.onClose?(.disconnected)
        try await settled { !model.isConnected }
        _ = vc.layoutForSnapshot()
        #expect(!vc.hasMountedConnectedCards)
        #expect(vc.fittedWindowHeight >= 80 && vc.fittedWindowHeight < 400)

        // Reconnect again: connected cards cleanly remount on demand
        openerState.shouldConnect = true
        model.connect()
        try await settled { model.isConnected }
        _ = vc.layoutForSnapshot()
        #expect(vc.hasMountedConnectedCards)
        #expect(vc.fittedWindowHeight > 400)

        // Closing while disconnected also keeps cards released
        openerState.shouldConnect = false
        openerState.activeHeadset?.onClose?(.disconnected)
        try await settled { !model.isConnected }
        vc.handleWindowClose()
        #expect(!vc.hasMountedConnectedCards)
    }

    @Test("Disconnect while the panel is closed releases connected controls before reopening")
    func disconnectWhileClosed() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        controller.start()
        defer { controller.stop() }
        model.connect()
        try await settled { model.isConnected }
        let panel = NativePanelViewController(
            size: PanelSize(), model: model, loginItem: .offline(), controller: controller
        )
        _ = panel.view
        panel.prepareForDisplay()
        try #require(panel.hasMountedConnectedCards)
        panel.handleWindowClose()

        // A separate update consumes the one-shot display observation while hidden.
        controller.showHistory = true
        await settleMainActor()
        headset.onClose?(.disconnected)
        try await settled { !model.isConnected && !panel.hasMountedConnectedCards }
        controller.showHistory = false
        panel.prepareForDisplay()
        #expect(panel.fittedWindowHeight < 400)
    }

    @Test("Retry text recovers after the hidden connecting state lays it out with no width")
    func retryAfterConnecting() throws {
        let button = NativeTextButton(title: "Try again", font: .systemFont(ofSize: 11), color: .labelColor)
        button.contentInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        let label = try #require(button.subviews.compactMap { $0 as? NSTextField }.first)
        button.isHidden = true
        button.layout()
        button.isHidden = false
        button.setFrameSize(button.idealSize)
        button.layout()
        #expect(label.frame.width >= ceil(label.intrinsicContentSize.width))
        #expect(button.bounds.contains(label.frame))
    }

    @Test("Disconnected panel actions work with Space and respect disabled state")
    func keyboardActions() throws {
        let button = NativeTextButton(title: "Try again", font: .systemFont(ofSize: 11), color: .labelColor)
        var presses = 0
        button.onClick = { presses += 1 }
        let space = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        ))
        try #require(button.acceptsFirstResponder)
        button.keyDown(with: space)
        #expect(presses == 1)
        button.isEnabled = false
        #expect(!button.acceptsFirstResponder)
        #expect(!button.isAccessibilityEnabled())
        #expect(!button.accessibilityPerformPress())
        #expect(presses == 1)
    }

    @Test("Disconnected panel caps height cleanly on small displays and toggles History without retaining it")
    func disconnectedHeightCapAndHistoryToggle() throws {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }

        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let vc = NativePanelViewController(
            size: size,
            model: model,
            loginItem: .offline(),
            controller: controller,
            showWindowChrome: true
        )
        _ = vc.layoutForSnapshot()
        let fullHeight = vc.fittedWindowHeight
        #expect(fullHeight >= 80 && fullHeight < 400)

        // Toggle History on and back off
        weak var history: NativeHistoryPanelView?
        let historyHeight: CGFloat = try autoreleasepool {
            controller.showHistory = true
            _ = vc.layoutForSnapshot()
            history = vc.snapshotContentView.subviews.compactMap { $0 as? NativeHistoryPanelView }.first
            try #require(history != nil)
            let height = vc.fittedWindowHeight
            controller.showHistory = false
            _ = vc.layoutForSnapshot()
            return height
        }
        #expect(historyHeight > fullHeight)
        #expect(vc.fittedWindowHeight == fullHeight)
        #expect(history == nil)

        // Small display cap
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 164)
        #expect(size.available == 120)
        _ = vc.layoutForSnapshot()
        #expect(vc.fittedWindowHeight == 140)
    }
}
