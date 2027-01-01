import Foundation
import Observation

struct ShortcutAction: Identifiable {
    let id: String
    let title: String
}

@MainActor @Observable
final class ShortcutCenter {
    var onEvent: ((String, Bool) -> Void)?
    var beforeRecording: (() async -> Bool)?

    private(set) var actions: [ShortcutAction] = []
    private(set) var bindings: [String: Shortcut]
    private(set) var unavailable: Set<String> = [] {
        didSet {
            dismissedUnavailable.formIntersection(unavailable)
            if needsAttention {
                attentionGeneration &+= 1
                if attentionGeneration == 0 { attentionGeneration = 1 }
            }
        }
    }
    private(set) var attentionGeneration: UInt32 = 0
    private var dismissedUnavailable: Set<String> = []
    var needsAttention: Bool { !unavailable.isSubset(of: dismissedUnavailable) }

    func dismissUnavailable() { dismissedUnavailable = unavailable }

    private(set) var editing: String?
    private(set) var recording = false
    private(set) var feedback: [String: String] = [:]

    private let registry: any ShortcutRegistry
    private let defaults: UserDefaults?
    private static let storageKey = "globalShortcuts.v1"
    private var registrations: [String: (token: UUID, remove: () -> Void)] = [:]
    // A press suppressed during lock or preflight stays suppressed until its actual key-up.
    private var downKeys: Set<String> = []
    private var held: Set<String> = []
    private var session: UUID?
    private var locked = false
    private var stopped = false

    convenience init(sample: Bool = false) {
        self.init(registry: CarbonShortcuts.Registry(), defaults: sample ? nil : .standard)
        stopped = sample
    }

    init(registry: any ShortcutRegistry, defaults: UserDefaults?) {
        self.registry = registry
        self.defaults = defaults
        bindings = defaults?.data(forKey: Self.storageKey).flatMap {
            try? JSONDecoder().decode([String: Shortcut].self, from: $0)
        } ?? [:]
    }

    func update(actions: [ShortcutAction]) {
        guard !stopped else { return }
        var ids = Set<String>()
        self.actions = actions.filter { ids.insert($0.id).inserted }
        feedback = feedback.filter { ids.contains($0.key) }
        unavailable.formIntersection(ids)
        for id in registrations.keys where !ids.contains(id) { unregister(id) }
        if let editing, !ids.contains(editing) { cancel(editing) }
        else { restore() }
    }

    func stop() {
        stopped = true
        resetSession()
        unregisterAll()
    }

    func setLocked(_ locked: Bool) {
        self.locked = locked
        if locked {
            if let editing { cancel(editing) }
            for id in held { release(id) }
        }
    }

    func begin(_ id: String) async {
        guard !locked, !stopped, editing == nil, actions.contains(where: { $0.id == id }) else { return }
        let request = UUID()
        session = request
        editing = id
        feedback[id] = nil
        let safe = await beforeRecording?() ?? true
        guard session == request else { return }
        guard safe, !Task.isCancelled else {
            cancel(id)
            feedback[id] = "Finish Quick Listen before recording."
            return
        }
        unregisterAll()
        if session == request { recording = true }
    }

    func cancel(_ id: String) {
        guard editing == id else { return }
        feedback[id] = nil
        resetSession()
        restore()
    }

    func save(_ shortcut: Shortcut, for id: String) {
        guard recording, editing == id else { return }
        guard let reserved = registry.reserved() else {
            feedback[id] = "Couldn’t check macOS shortcuts. Try again."
            return
        }
        if let problem = shortcut.problem(reserved: reserved) {
            feedback[id] = problem
            return
        }
        if let other = actions.first(where: { $0.id != id && bindings[$0.id] == shortcut }) {
            feedback[id] = "Already assigned to \(other.title)."
            return
        }

        resetSession()
        if register(shortcut, for: id) {
            bindings[id] = shortcut
            feedback[id] = nil
            persist()
        } else {
            feedback[id] = "Shortcut unavailable. Try another combination."
        }
        // The previous binding stays persisted until its replacement actually registers.
        restore()
    }

    func clear(_ id: String) {
        guard editing == nil, !stopped else { return }
        bindings[id] = nil
        feedback[id] = nil
        unavailable.remove(id)
        unregister(id)
        persist()
    }

    private func resetSession() {
        session = nil
        editing = nil
        recording = false
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(bindings) { defaults?.set(data, forKey: Self.storageKey) }
    }

    private func restore() {
        guard editing == nil, !stopped else { return }
        let missing = actions.map(\.id).filter { registrations[$0] == nil && bindings[$0] != nil }
        guard !missing.isEmpty else { return }
        let reserved = registry.reserved()
        for id in missing {
            guard let shortcut = bindings[id], let reserved,
                  shortcut.problem(reserved: reserved) == nil, register(shortcut, for: id) else {
                unavailable.insert(id)
                continue
            }
        }
    }

    private func register(_ shortcut: Shortcut, for id: String) -> Bool {
        let token = UUID()
        guard let remove = registry.register(shortcut, event: { [weak self] down in
            guard let self, self.registrations[id]?.token == token else { return }
            if down {
                guard self.downKeys.insert(id).inserted, !self.locked, self.editing == nil, !self.stopped else { return }
                self.held.insert(id)
                self.onEvent?(id, true)
            } else {
                self.downKeys.remove(id)
                self.release(id)
            }
        }) else { return false }
        registrations[id] = (token, remove)
        unavailable.remove(id)
        return true
    }

    private func release(_ id: String) {
        if held.remove(id) != nil { onEvent?(id, false) }
    }

    private func unregister(_ id: String) {
        registrations.removeValue(forKey: id)?.remove()
        downKeys.remove(id)
        release(id)
    }

    private func unregisterAll() {
        for id in registrations.keys { unregister(id) }
    }
}
