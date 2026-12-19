import AppKit
import Carbon.HIToolbox
import Testing
import MuffleLink
@testable import MuffleApp

@MainActor private final class FakeRegistry: ShortcutRegistry {
    var reservedKeys: Set<Shortcut>? = []
    var occupied: Set<Shortcut> = []
    var active: [Shortcut: (Bool) -> Void] = [:]
    var attempts = 0

    func reserved() -> Set<Shortcut>? { reservedKeys }
    func register(_ shortcut: Shortcut, event: @escaping (Bool) -> Void) -> (() -> Void)? {
        attempts += 1
        guard !occupied.contains(shortcut), active[shortcut] == nil else { return nil }
        active[shortcut] = event
        return { self.active[shortcut] = nil }
    }
}

@MainActor struct ShortcutTests {
    private let suite = "ShortcutTests.\(UUID())"
    private let registry = FakeRegistry()
    private let actions = [ShortcutAction(id: "hold", title: "Quick Listen"),
                           ShortcutAction(id: "scene", title: "Music")]
    private let first = Shortcut(key: kVK_F13)
    private let second = Shortcut(key: kVK_F14, flags: .control)
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    private func makeCenter() -> ShortcutCenter {
        let center = ShortcutCenter(registry: registry, defaults: defaults)
        center.update(actions: actions)
        return center
    }

    private func bind(_ center: ShortcutCenter, _ key: Shortcut, to id: String = "hold") async {
        await center.begin(id)
        center.save(key, for: id)
    }

    @Test func unavailableBindingSurfacesInPanelAndClears() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter()
        await bind(center, first)
        center.stop()
        registry.occupied.insert(first)
        let next = makeCenter()
        let controller = SceneController(model: HeadsetModel(), sample: true, shortcuts: next)
        next.update(actions: actions)
        #expect(controller.issue?.contains("Manage > Shortcuts") == true)
        controller.dismissIssue()
        #expect(controller.issue == nil)
        registry.occupied.remove(first)
        next.update(actions: actions)
        #expect(next.unavailable.isEmpty)
        await bind(next, second)
        registry.occupied.insert(second)
        await next.begin("scene")
        next.cancel("scene")
        #expect(next.unavailable == ["hold"])
        #expect(controller.issue?.contains("Manage > Shortcuts") == true)
        next.clear("hold")
        #expect(controller.issue == nil)
        next.stop()
    }

    @Test func policyAndSystemShortcutLookup() {
        #expect(Shortcut.systemShortcuts() != nil)
        #expect(first.problem(reserved: []) == nil)
        #expect(first.problem(reserved: [first]) != nil)
        #expect(second.label == "⌃F14")
        for key in [kVK_ANSI_N, kVK_ANSI_Q, kVK_ANSI_W, kVK_Tab, kVK_Space] {
            #expect(Shortcut(key: key, flags: .command).problem(reserved: []) != nil)
        }
        #expect(Shortcut(key: kVK_ANSI_A).problem(reserved: []) != nil)
        #expect(Shortcut(key: kVK_ANSI_A, flags: .shift).problem(reserved: []) != nil)
        #expect(Shortcut(key: kVK_ANSI_A, flags: .option).problem(reserved: []) == nil)
    }

    @Test func restoreCancelDuplicateAndClear() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter()
        #expect(registry.active.isEmpty)
        await bind(center, first)
        await bind(center, second, to: "scene")
        center.stop()
        #expect(registry.active.isEmpty)
        let restored = makeCenter()
        let attempts = registry.attempts
        restored.update(actions: actions)
        #expect(registry.attempts == attempts)
        #expect(registry.active.count == 2)
        await restored.begin("hold")
        #expect(registry.active.isEmpty)
        restored.save(second, for: "hold")
        #expect(restored.recording && restored.feedback["hold"]?.contains("Music") == true)
        #expect(registry.active.isEmpty)
        restored.cancel("hold")
        #expect(registry.active.count == 2)
        restored.clear("scene")
        #expect(registry.active[second] == nil)
        restored.stop()
        let reopened = makeCenter()
        #expect(reopened.bindings == ["hold": first])
        reopened.stop()
    }

    @Test func failedChangeRollsBackAndMissingRegistrationRecovers() async {
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter()
        await bind(center, first)
        registry.occupied.insert(second)
        await bind(center, second)
        #expect(center.feedback["hold"] != nil && center.unavailable.isEmpty)
        #expect(registry.active[first] != nil)
        registry.occupied.insert(first)
        await bind(center, second)
        #expect(center.unavailable == ["hold"])
        #expect(center.bindings["hold"] == first)
        center.stop()
        registry.occupied = []
        registry.reservedKeys = [first]
        let restored = makeCenter()
        #expect(restored.unavailable == ["hold"] && registry.active.isEmpty)
        registry.reservedKeys = []
        restored.update(actions: actions)
        #expect(restored.unavailable.isEmpty && registry.active[first] != nil)
        restored.stop()
    }

    @Test func balancesPressOnLockRemovalAndStopAndDropsStaleEvents() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter()
        var events: [Bool] = []
        center.onEvent = { id, pressed in
            #expect(id == "hold")
            events.append(pressed)
        }
        await bind(center, first)
        let old = try #require(registry.active[first])
        old(true)
        old(true)
        center.setLocked(true)
        old(true)
        center.setLocked(false)
        old(true)
        #expect(events == [true, false])
        old(false)
        old(true)
        center.update(actions: [])
        #expect(registry.active.isEmpty)
        center.update(actions: actions)
        let current = try #require(registry.active[first])
        current(true)
        old(false)
        current(true)
        #expect(events == [true, false, true, false, true])
        center.stop()
        current(false)
        current(true)
        #expect(events == [true, false, true, false, true, false])
    }

    @Test func recordingWaitsForRecoveryAndRejectsAStaleCompletion() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = makeCenter()
        await bind(center, first)
        let press = try #require(registry.active[first])
        var events: [Bool] = []
        center.onEvent = { _, down in events.append(down) }
        press(true)
        center.beforeRecording = {
            #expect(!center.recording && registry.active[first] != nil)
            press(false)
            press(true)
            return false
        }
        await center.begin("hold")
        #expect(events == [true, false])
        #expect(center.editing == nil && registry.active[first] != nil)
        center.beforeRecording = { [weak center] in
            center?.cancel("hold")
            return true
        }
        await center.begin("hold")
        #expect(!center.recording && registry.active[first] != nil)
        center.beforeRecording = nil
        await center.begin("hold")
        #expect(center.recording && registry.active.isEmpty)
        center.setLocked(true)
        #expect(!center.recording && registry.active[first] != nil)
        center.stop()
    }
}
