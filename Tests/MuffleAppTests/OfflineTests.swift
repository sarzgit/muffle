import AppKit
import ServiceManagement
import Testing
@testable import MuffleApp

@MainActor
struct OfflineTests {
    @Test("Malformed offline requests never select live startup", arguments: [
        ["--snapshot"], ["--snapshot", ""], ["--snapshot", "   "], ["--snapshot", "--demo"],
        ["--snapshot", "-x"], ["--snapshot=panel.png"], ["--demo", "--snapshot", "panel.png"],
        ["--snapshot", "panel.png", "typo"], ["--snapshot", "panel.png", "ambient", "extra"],
        ["--snapshot", "one.png", "--snapshot", "two.png"]
    ])
    func malformed(arguments: [String]) {
        #expect(Snapshot.request(arguments) == .invalid)
    }

    @Test func offlineModes() {
        #expect(Snapshot.request([]) == .live)
        #expect(Snapshot.request(["-psn_0_1"]) == .live)
        #expect(Snapshot.request(["--demo"]) == .demo)
        #expect(Snapshot.request(["--snapshot", "my panel.png"]) == .image("my panel.png", "default"))
        for variant in ["default", "ambient", "disconnected", "xm5", "wfxm5", "ult", "unsupported"] {
            #expect(Snapshot.request(["--snapshot", "out.png", variant]) == .image("out.png", variant))
        }
    }

    @Test func staleLoginStatusCannotUndoNewerToggle() async {
        let item = LoginItem(read: { .notRegistered }, change: { _ in .enabled })
        let pending = item.reload(force: true)
        item.set(true)
        await pending?.value
        #expect(item.isEnabled)
    }

    @Test func failedRelaunchDoesNotQuit() {
        var quit = false
        let url = URL(fileURLWithPath: "/example/Muffle.app")
        #expect(throws: CocoaError.self) {
            try AppMover.relaunch(at: url, run: { _ in throw CocoaError(.fileNoSuchFile) }, quit: { quit = true })
        }
        #expect(!quit)
    }

    @Test func menuIconOnLowerDisplay() {
        let screen = NSRect(x: 0, y: -900, width: 1440, height: 900)
        #expect(AppDelegate.isOnScreen(NSRect(x: 123, y: -24, width: 20, height: 24), screen: screen))
        #expect(!AppDelegate.isOnScreen(.zero, screen: screen))
        #expect(!AppDelegate.isOnScreen(NSRect(x: 123, y: 10, width: 20, height: 24), screen: screen))
    }
}
