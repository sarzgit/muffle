@preconcurrency import IOBluetooth

/// Finds paired Sony headphones by the control service they advertise, not by name.
///
/// Two protocol families exist. Muffle talks only to the newer one (v2), and opens the RFCOMM channel
/// that the v2 service record names. Devices with only the older service are reported, never opened:
/// on the WH-1000XM4 the v2 battery read has powered the headphones off.
@MainActor
public enum HeadphoneFinder {
    /// v2 control service 956C7B26-D49A-4BA8-B03F-B17D393CB6E2.
    static let v2UUIDBytes: [UInt8] = [
        0x95, 0x6C, 0x7B, 0x26, 0xD4, 0x9A, 0x4B, 0xA8,
        0xB0, 0x3F, 0xB1, 0x7D, 0x39, 0x3C, 0xB6, 0xE2,
    ]
    /// Older control service 96CC203E-5068-46AD-B32D-E316F5E069BA (WH-1000XM3, WH-1000XM4…).
    static let legacyUUIDBytes: [UInt8] = [
        0x96, 0xCC, 0x20, 0x3E, 0x50, 0x68, 0x46, 0xAD,
        0xB3, 0x2D, 0xE3, 0x16, 0xF5, 0xE0, 0x69, 0xBA,
    ]

    static let v2UUID = IOBluetoothSDPUUID(bytes: v2UUIDBytes, length: v2UUIDBytes.count)
    static let legacyUUID = IOBluetoothSDPUUID(bytes: legacyUUIDBytes, length: legacyUUIDBytes.count)

    public enum Family: Equatable, Sendable {
        /// The v2 service, with the RFCOMM channel its record names.
        case v2(channel: BluetoothRFCOMMChannelID)
        /// Only the older service. Never opened.
        case legacy
        /// Neither service in the cached records.
        case unknown
    }

    /// What the cached service records say. Sends nothing to the device.
    public static func family(of device: IOBluetoothDevice) -> Family {
        if let record = device.getServiceRecord(for: v2UUID) {
            var channel: BluetoothRFCOMMChannelID = 0
            if record.getRFCOMMChannelID(&channel) == kIOReturnSuccess, channel > 0 { return .v2(channel: channel) }
        }
        if device.getServiceRecord(for: legacyUUID) != nil { return .legacy }
        return .unknown
    }

    /// When each device was last asked for its service records, by address.
    private static var lastQueried: [String: ContinuousClock.Instant] = [:]
    /// A device whose cached records have neither Sony service is asked again at most this often,
    /// so non-Sony audio (AirPods, speakers) isn't queried on every retry, but stale records on a
    /// Sony headset still get refreshed.
    static let requeryInterval: Duration = .seconds(600)

    /// Like `family(of:)`, but when the cache doesn't know the device, asks it for its service
    /// records first (a standard SDP query; no control command is sent). A device with no cached
    /// records is always asked; one whose records lack both Sony services, at most every 10 minutes.
    public static func resolve(_ device: IOBluetoothDevice) async -> Family {
        let cached = family(of: device)
        guard cached == .unknown, device.isConnected() else { return cached }
        let hasRecords = !(device.services?.isEmpty ?? true)
        let key = device.addressString ?? ""
        if hasRecords, let last = lastQueried[key], ContinuousClock.now - last < requeryInterval { return cached }
        lastQueried[key] = ContinuousClock.now
        await ServiceQuery.run(on: device)
        return family(of: device)
    }

    /// Connected audio devices, the ones worth asking about.
    static func connectedAudioDevices() -> [IOBluetoothDevice] {
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return paired.filter { $0.isConnected() && $0.deviceClassMajor == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorAudio) }
    }

    /// Every connected Sony headset: v2 ones first (to try in turn), then older ones (to report).
    /// Devices whose records are cached are used straight away; the others are only asked (a few
    /// seconds each) when no cached v2 headset is connected.
    public static func connected() async -> [(device: IOBluetoothDevice, family: Family)] {
        var v2: [(IOBluetoothDevice, Family)] = []
        var legacy: [(IOBluetoothDevice, Family)] = []
        var uncached: [IOBluetoothDevice] = []
        for device in connectedAudioDevices() {
            switch family(of: device) {
            case .v2(let channel): v2.append((device, .v2(channel: channel)))
            case .legacy: legacy.append((device, .legacy))
            case .unknown: uncached.append(device)
            }
        }
        if v2.isEmpty, !uncached.isEmpty {
            let tasks = uncached.map { device in (device, Task { @MainActor in await resolve(device) }) }
            for (device, task) in tasks {
                switch await task.value {
                case .v2(let channel): v2.append((device, .v2(channel: channel)))
                case .legacy: legacy.append((device, .legacy))
                case .unknown: continue
                }
            }
        }
        return v2 + legacy
    }
}

/// One SDP query, waited for with a time limit. IOBluetooth reports completion through an informal
/// delegate method on the target object.
///
/// The target stays alive until IOBluetooth calls back (or a long backstop passes), even after the
/// caller has stopped waiting, so a late callback never reaches a freed object.
@MainActor
final class ServiceQuery: NSObject {
    private var continuation: CheckedContinuation<Void, Never>?
    private static var running: [ObjectIdentifier: ServiceQuery] = [:]
    /// How long the caller waits.
    static let timeout: Duration = .seconds(3)
    /// How long the target is kept for a callback that hasn't come.
    static let backstop: Duration = .seconds(60)

    /// Asks for every service record. (The UUID-filtered variant returns success on macOS 27.2 without
    /// starting a query, so the records are filtered afterwards by `family(of:)` instead.)
    static func run(on device: IOBluetoothDevice) async {
        let query = ServiceQuery()
        let key = ObjectIdentifier(query)
        await withCheckedContinuation { continuation in
            query.continuation = continuation
            guard device.performSDPQuery(query) == kIOReturnSuccess else {
                query.resumeCaller()
                return
            }
            running[key] = query
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                query.resumeCaller()
                try? await Task.sleep(for: backstop)
                running[key] = nil
            }
        }
    }

    private func resumeCaller() {
        continuation?.resume()
        continuation = nil
    }

    private func completed() {
        resumeCaller()
        ServiceQuery.running[ObjectIdentifier(self)] = nil
    }

    /// May arrive on any thread; the work hops to the main actor.
    @objc nonisolated func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        Task { @MainActor in self.completed() }
    }
}
