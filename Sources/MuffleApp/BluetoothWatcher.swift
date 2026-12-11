import Foundation
@preconcurrency import IOBluetooth

/// Calls back when any Bluetooth device connects, and every 30 seconds as a fallback,
/// so Muffle picks the headphones up again after they reconnect or another app lets go.
@MainActor
final class BluetoothWatcher: NSObject {
    private var onConnect: (() -> Void)?
    private var onFallback: (() -> Void)?
    private var notification: IOBluetoothUserNotification?
    private var timer: Timer?

    func start(onConnect: @escaping () -> Void, onFallback: @escaping () -> Void) {
        guard self.onConnect == nil else { return }
        self.onConnect = onConnect
        self.onFallback = onFallback
        notification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(deviceConnected(_:device:)))
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onFallback?() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func deviceConnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        // Audio comes up a moment before the control service is ready.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.onConnect?() }
        }
    }
}
