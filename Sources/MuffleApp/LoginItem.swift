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

    init() { reload() }

    /// Queries macOS login-item status off the main thread so cold and warm opens never stall on IPC.
    func reload() {
        Task { @MainActor [weak self] in
            let status = await Task.detached(priority: .utility) { SMAppService.mainApp.status }.value
            self?.apply(status)
        }
    }

    private func apply(_ status: SMAppService.Status) {
        let enabled = status == .enabled || status == .requiresApproval
        let approval = status == .requiresApproval
        if isEnabled != enabled { isEnabled = enabled }
        if needsApproval != approval { needsApproval = approval }
    }

    func set(_ enabled: Bool) {
        error = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            self.error = "Couldn't change Open at login"
        }
        apply(SMAppService.mainApp.status)
    }

    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
