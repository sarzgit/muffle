import Foundation
@preconcurrency import IOBluetooth

/// Calls back when any Bluetooth device connects, and every 30 seconds as a fallback,
/// so Muffle picks the headphones up again after they reconnect or another app lets go.
@MainActor
final class BluetoothWatcher: NSObject {
    private var onConnect: (() -> Void)?
    private var onFallback: (() -> Void)?
    private var notification: IOBluetoothUserNotification?
    private var fallbackTimer: Timer?
    private var pendingConnectTimers: [Timer] = []
    private let connectDelays: [TimeInterval]
    private let fallbackInterval: TimeInterval
    private let registerConnectNotifications: Bool

    init(
        connectDelays: [TimeInterval] = [0.4, 2.0],
        fallbackInterval: TimeInterval = 30,
        registerConnectNotifications: Bool = true
    ) {
        self.connectDelays = connectDelays
        self.fallbackInterval = fallbackInterval
        self.registerConnectNotifications = registerConnectNotifications
        super.init()
    }

    func start(onConnect: @escaping () -> Void, onFallback: @escaping () -> Void) {
        guard self.onConnect == nil else { return }
        self.onConnect = onConnect
        self.onFallback = onFallback
        if registerConnectNotifications {
            notification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(deviceConnected(_:device:)))
        }
        let timer = Timer(timeInterval: fallbackInterval, repeats: true) { [weak self] fired in
            guard let self else {
                fired.invalidate()
                return
            }
            MainActor.assumeIsolated { self.onFallback?() }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    func stop() {
        notification?.unregister()
        notification = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        for timer in pendingConnectTimers {
            timer.invalidate()
        }
        pendingConnectTimers.removeAll()
        onConnect = nil
        onFallback = nil
    }

    /// IOBluetooth can deliver connect notifications on a background CoreBluetooth/IOBluetooth queue
    /// (such as `IOBluetoothCoreBluetoothCoordinator` on macOS 27.2). Keep the `@objc` entry point
    /// `nonisolated` and hop to `@MainActor` before touching isolated state or scheduling timers.
    @objc nonisolated package func deviceConnected(_ note: IOBluetoothUserNotification?, device: IOBluetoothDevice?) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.scheduleConnectRetries() }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.scheduleConnectRetries() }
            }
        }
    }

    private func scheduleConnectRetries() {
        guard onConnect != nil else { return }
        // Coalesce bursty connect notifications while preserving both the fast and follow-up retry windows.
        for timer in pendingConnectTimers {
            timer.invalidate()
        }
        pendingConnectTimers.removeAll()

        // Try quickly once audio comes up, with a 2-second follow-up in case the control service
        // finishes registering a moment later (connect is a no-op if already connected).
        for delay in connectDelays {
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] fired in
                let firedID = ObjectIdentifier(fired)
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingConnectTimers.removeAll { ObjectIdentifier($0) == firedID }
                    self.onConnect?()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            pendingConnectTimers.append(timer)
        }
    }
}
