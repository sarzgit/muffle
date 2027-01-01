@preconcurrency import CoreBluetooth
import Foundation

/// Settles macOS Bluetooth permission before any channel is opened.
///
/// Why: if the permission prompt is still on screen, `openRFCOMMChannelSync` gives up waiting, but
/// the system finishes opening the channel after the user clicks Allow. That channel has no owner and
/// holds the headphones' only control slot until their link drops. Asking first avoids it.
@MainActor
enum BluetoothPermission {
    enum Status: Equatable { case allowed, denied }

    static func ensure() async -> Status {
        switch CBManager.authorization {
        case .allowedAlways: return .allowed
        case .denied, .restricted: return .denied
        case .notDetermined: return await request()
        @unknown default: return await request()
        }
    }

    /// Creating a central manager shows the prompt; its state updates once the user answers.
    /// Every caller waiting meanwhile shares the one prompt and gets the same answer.
    private static func request() async -> Status {
        await withCheckedContinuation { continuation in
            if let waiter = pending {
                waiter.callers.append(continuation)
                return
            }
            let waiter = Waiter()
            waiter.callers.append(continuation)
            pending = waiter
            waiter.manager = CBCentralManager(delegate: waiter, queue: .main)
        }
    }

    private static var pending: Waiter?

    @MainActor
    private final class Waiter: NSObject, CBCentralManagerDelegate {
        var manager: CBCentralManager?
        var callers: [CheckedContinuation<Status, Never>] = []

        nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let deliver: @MainActor @Sendable () -> Void = {
                guard CBManager.authorization != .notDetermined, BluetoothPermission.pending === self else { return }
                BluetoothPermission.pending = nil
                let answer: Status = CBManager.authorization == .allowedAlways ? .allowed : .denied
                for caller in self.callers { caller.resume(returning: answer) }
                self.callers.removeAll()
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(deliver)
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated(deliver)
                }
            }
        }
    }
}
