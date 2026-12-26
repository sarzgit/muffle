import Observation
import ServiceManagement

/// "Open at login", backed by the system's login items (System Settings › General › Login Items).
@MainActor
@Observable
final class LoginItem {
    private(set) var isEnabled = false
    /// macOS sometimes wants the user to confirm in System Settings before the item takes effect.
    private(set) var needsApproval = false
    private(set) var error: String?

    private var lastReloaded: ContinuousClock.Instant?
    private static let minReloadInterval: Duration = .seconds(2)

    private let read: @Sendable () -> SMAppService.Status
    private let change: (Bool) throws -> SMAppService.Status
    private var revision = 0

    init(read: @escaping @Sendable () -> SMAppService.Status = { SMAppService.mainApp.status },
         change: @escaping (Bool) throws -> SMAppService.Status = { enabled in
             if enabled { try SMAppService.mainApp.register() }
             else { try SMAppService.mainApp.unregister() }
             return SMAppService.mainApp.status
         }) {
        self.read = read
        self.change = change
        reload(force: true)
    }

    static func offline() -> LoginItem {
        LoginItem(read: { .notRegistered }, change: { _ in .notRegistered })
    }

    /// Queries macOS login-item status off the main thread so cold and warm opens never stall on IPC.
    @discardableResult
    func reload(force: Bool = false) -> Task<Void, Never>? {
        let now = ContinuousClock.now
        if !force, let lastReloaded, now - lastReloaded < Self.minReloadInterval { return nil }
        lastReloaded = now
        revision += 1
        return Task { @MainActor [weak self, revision, read] in
            let status = await Task.detached(priority: .utility, operation: read).value
            guard let self, self.revision == revision else { return }
            apply(status)
        }
    }

    private func apply(_ status: SMAppService.Status) {
        let enabled = status == .enabled || status == .requiresApproval
        let approval = status == .requiresApproval
        if isEnabled != enabled { isEnabled = enabled }
        if needsApproval != approval { needsApproval = approval }
    }

    func set(_ enabled: Bool) {
        revision += 1
        error = nil
        do {
            apply(try change(enabled))
        } catch {
            self.error = "Couldn't change Open at login"
            reload(force: true)
        }
    }

    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
