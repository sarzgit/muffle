import AppKit
@testable import MuffleApp
@testable import MuffleLink
import MuffleWire
import Testing

@MainActor
@Suite("Crema panel window and disconnected lifecycle")
struct CremaPanelLifecycleTests {
    private func settled(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test("Borderless PanelWindow accepts key/main focus and closes via Esc, Cmd+W, and performClose")
    func panelWindowChromeAndCloseActions() throws {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }
        let size = PanelSize()
        let vc = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        _ = vc.view

        let window = PanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 398, height: vc.fittedWindowHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = vc
        defer { window.close() }

        #expect(window.canBecomeKey)
        #expect(window.canBecomeMain)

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

    @Test("Cold-disconnected, connected, disconnect and reconnect resize CremaWindowController cleanly")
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
        let vc = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        let window = PanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 398, height: 160),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = vc
        defer { window.close() }

        vc.prepareForDisplay()
        try await settled { vc.fittedWindowHeight >= 150 && vc.fittedWindowHeight < 300 }
        let disconnectedHeight = vc.fittedWindowHeight

        openerState.shouldConnect = true
        model.connect()
        try await settled { model.isConnected && vc.fittedWindowHeight > disconnectedHeight + 100 }
        let connectedHeight = vc.fittedWindowHeight

        openerState.shouldConnect = false
        openerState.activeHeadset?.onClose?(.disconnected)
        try await settled { !model.isConnected && vc.fittedWindowHeight < connectedHeight - 100 }

        openerState.shouldConnect = true
        model.connect()
        try await settled { model.isConnected && vc.fittedWindowHeight >= connectedHeight - 2 }

        openerState.shouldConnect = false
        openerState.activeHeadset?.onClose?(.disconnected)
        try await settled { !model.isConnected }
        vc.handleWindowClose()
        #expect(!controller.panel.presented)
    }

    @Test("Disconnect while the panel is closed updates height before reopening")
    func disconnectWhileClosed() async throws {
        let headset = SampleHeadset(variant: "default")
        let model = HeadsetModel(opener: { headset })
        let controller = SceneController(model: model, sample: true)
        controller.start()
        defer { controller.stop() }
        model.connect()
        try await settled { model.isConnected }

        let vc = CremaWindowController(size: PanelSize(), loginItem: .offline(), controller: controller)
        _ = vc.view
        vc.prepareForDisplay()
        try await settled { vc.fittedWindowHeight > 300 }
        let connectedHeight = vc.fittedWindowHeight

        vc.handleWindowClose()
        controller.showHistory = true
        await settleMainActor()
        headset.onClose?(.disconnected)
        try await settled { !model.isConnected }
        controller.showHistory = false
        vc.prepareForDisplay()
        try await settled { vc.fittedWindowHeight < connectedHeight - 80 }
    }

    @Test("Disconnected panel caps height cleanly on small displays and toggles History")
    func disconnectedHeightCapAndHistoryToggle() async throws {
        let model = HeadsetModel(opener: { throw HeadsetError.noHeadphones })
        let controller = SceneController(model: model, sample: true)
        defer { controller.stop() }

        let size = PanelSize()
        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 1000)
        let vc = CremaWindowController(size: size, loginItem: .offline(), controller: controller)
        _ = vc.view
        vc.prepareForDisplay()
        try await settled { vc.fittedWindowHeight >= 150 && vc.fittedWindowHeight < 350 }
        let fullHeight = vc.fittedWindowHeight

        controller.showHistory = true
        try await settled { vc.fittedWindowHeight > fullHeight + 50 }

        controller.showHistory = false
        try await settled { abs(vc.fittedWindowHeight - fullHeight) <= 1 }

        size.prepareForOpen(resetPosition: true, windowHeight: nil, targetHeight: 164)
        #expect(size.available == 120)
        try await settled { vc.fittedWindowHeight == 120 }
    }
}
