import CoreAudio
import Foundation

// MARK: - CoreAudio System Abstraction

/// Opaque listener handle returned by `CoreAudioSystemBackend`.
struct CoreAudioListenerToken: Hashable, Sendable {
    let id: UInt64
}

/// Read-only snapshot of a CoreAudio device's routing metadata.
struct CoreAudioDeviceInfo: Equatable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let transportType: UInt32
    let outputStreamCount: Int
    let isRunningSomewhere: Bool

    var isBluetoothTransport: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }
}

/// Read-only snapshot of a CoreAudio client process's output state.
/// Never reads bundle IDs, track metadata, or captures audio.
struct CoreAudioProcessOutputInfo: Equatable, Sendable {
    let id: AudioObjectID
    let isRunningOutput: Bool
    /// Output-scoped `kAudioProcessPropertyDevices` (`kAudioObjectPropertyScopeOutput`).
    /// Nil if the property is unreadable or unsupported on this process.
    let outputDeviceIDs: [AudioDeviceID]?
}

/// Abstraction over CoreAudio HAL queries and property listeners so live detection and
/// unit tests execute the exact same route-matching, filtering, and listener-lifecycle logic.
protocol CoreAudioSystemBackend: AnyObject, Sendable {
    /// Checks runtime OS version and CoreAudio property availability without attaching listeners.
    func checkOutputActivitySupport() -> HistorySupportStatus

    /// Lists all CoreAudio output/input devices currently known to the HAL.
    func allDevices() -> [CoreAudioDeviceInfo]

    /// Lists all CoreAudio process objects currently connected to the HAL.
    func allProcessObjects() -> [AudioObjectID]

    /// Reads output-only running flag and output-scoped device IDs for a process object.
    func processOutputInfo(for processID: AudioObjectID) -> CoreAudioProcessOutputInfo?

    /// Attaches a property listener on `queue`. Returns nil if registration fails.
    func addListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken?

    /// Removes a previously registered listener.
    func removeListener(_ token: CoreAudioListenerToken)
}

// MARK: - Live CoreAudio Backend

/// Production CoreAudio HAL backend. Uses read-only property queries and listeners only.
/// Zero audio capture, zero taps, zero microphone or screen permissions, zero bundle ID reads.
final class LiveCoreAudioBackend: CoreAudioSystemBackend, @unchecked Sendable {
    private struct Registration {
        let objectID: AudioObjectID
        var address: AudioObjectPropertyAddress
        let queue: DispatchQueue
        let block: AudioObjectPropertyListenerBlock
    }

    private let lock = NSLock()
    private var nextTokenID: UInt64 = 1
    private var registrations: [CoreAudioListenerToken: Registration] = [:]

    func checkOutputActivitySupport() -> HistorySupportStatus {
        let minVersion = OperatingSystemVersion(majorVersion: 14, minorVersion: 2, patchVersion: 0)
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(minVersion) else {
            return .unsupported(reason: "Requires macOS 14.2 or later for output activity signals.")
        }

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processListAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectHasProperty(systemObject, &devicesAddress),
              AudioObjectHasProperty(systemObject, &processListAddress)
        else {
            return .unsupported(reason: "Core Audio output activity signals are unavailable on this Mac.")
        }

        // Probe process-object output property support if at least one process exists.
        if let sampleProcess = allProcessObjects().first {
            var runningOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var devicesOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyDevices,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            if !AudioObjectHasProperty(sampleProcess, &runningOutAddr)
                || !AudioObjectHasProperty(sampleProcess, &devicesOutAddr)
            {
                return .unsupported(reason: "Output-scoped process audio properties are unavailable.")
            }
        }
        return .supported
    }

    func allDevices() -> [CoreAudioDeviceInfo] {
        let ids: [AudioDeviceID] = readObjectIDArray(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDevices,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? []

        return ids.compactMap { deviceID in
            guard let uid = readDeviceUID(deviceID: deviceID) else { return nil }
            let transport = readUInt32(
                objectID: deviceID,
                selector: kAudioDevicePropertyTransportType,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? kAudioDeviceTransportTypeUnknown
            let outputStreams = countOutputStreams(deviceID: deviceID)
            let runningSomewhere = (readUInt32(
                objectID: deviceID,
                selector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                scope: kAudioObjectPropertyScopeGlobal
            ) ?? 0) != 0
            return CoreAudioDeviceInfo(
                id: deviceID,
                uid: uid,
                transportType: transport,
                outputStreamCount: outputStreams,
                isRunningSomewhere: runningSomewhere
            )
        }
    }

    func allProcessObjects() -> [AudioObjectID] {
        readObjectIDArray(
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyProcessObjectList,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? []
    }

    func processOutputInfo(for processID: AudioObjectID) -> CoreAudioProcessOutputInfo? {
        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(processID, &runningAddr) else { return nil }
        guard let running = readUInt32(
            objectID: processID,
            selector: kAudioProcessPropertyIsRunningOutput,
            scope: kAudioObjectPropertyScopeGlobal
        ) else {
            return nil
        }

        // Only read output-scoped device IDs when output is running to keep HAL calls minimal.
        let outputDevices: [AudioDeviceID]?
        if running != 0 {
            outputDevices = readObjectIDArray(
                objectID: processID,
                selector: kAudioProcessPropertyDevices,
                scope: kAudioObjectPropertyScopeOutput
            )
        } else {
            outputDevices = []
        }

        return CoreAudioProcessOutputInfo(
            id: processID,
            isRunningOutput: running != 0,
            outputDeviceIDs: outputDevices
        )
    }

    func addListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> CoreAudioListenerToken? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }

        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block)
        guard status == noErr else { return nil }

        lock.lock()
        let token = CoreAudioListenerToken(id: nextTokenID)
        nextTokenID &+= 1
        registrations[token] = Registration(objectID: objectID, address: address, queue: queue, block: block)
        lock.unlock()
        return token
    }

    func removeListener(_ token: CoreAudioListenerToken) {
        lock.lock()
        guard var reg = registrations.removeValue(forKey: token) else {
            lock.unlock()
            return
        }
        lock.unlock()
        _ = AudioObjectRemovePropertyListenerBlock(reg.objectID, &reg.address, reg.queue, reg.block)
    }

    // MARK: - CoreAudio Property Helpers

    private func readObjectIDArray(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.stride
        var buffer = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        let status = buffer.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let ptr = rawBuffer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        let actualCount = Int(size) / MemoryLayout<AudioObjectID>.stride
        return Array(buffer.prefix(actualCount))
    }

    private func readUInt32(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func readDeviceUID(deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var cfUID: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfUID)
        guard status == noErr, let unwrapped = cfUID?.takeRetainedValue() else { return nil }
        return unwrapped as String
    }

    private func countOutputStreams(deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return 0 }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.stride
    }
}

// MARK: - CoreAudio Route & Activity Evaluation (Pure Logic)

enum CoreAudioRouteEvaluator {
    struct EvaluationResult: Equatable, Sendable {
        let matchedDeviceIDs: Set<AudioDeviceID>
        let anyMatchedDeviceRunningIO: Bool
        let isConfirmedOutputActive: Bool
    }

    /// Evaluates whether active audio output is confirmed to be routed to the connected Bluetooth headset.
    ///
    /// Rules enforced:
    /// - Only Bluetooth / BluetoothLE devices with >= 1 output stream whose UID matches the headset MAC address.
    /// - Aggregate, virtual, built-in, USB, and input-only devices are ignored.
    /// - At least one matched headset device must report `isRunningSomewhere == true`.
    /// - At least one process must report `isRunningOutput == true` AND have non-empty output-scoped
    ///   `kAudioProcessPropertyDevices` targeting ONLY matched headset device(s) (ambiguous mixed routes ignored).
    /// - Overlapping output streams across multiple processes deduplicate into a single boolean.
    static func evaluate(
        normalizedBluetoothAddress: String,
        devices: [CoreAudioDeviceInfo],
        processes: [CoreAudioProcessOutputInfo]
    ) -> EvaluationResult {
        let matchedDevices = devices.filter { device in
            device.isBluetoothTransport
                && device.outputStreamCount > 0
                && DeviceIdentity.uid(device.uid, matchesNormalizedAddress: normalizedBluetoothAddress)
        }
        let matchedIDs = Set(matchedDevices.map(\.id))
        guard !matchedIDs.isEmpty else {
            return EvaluationResult(
                matchedDeviceIDs: [],
                anyMatchedDeviceRunningIO: false,
                isConfirmedOutputActive: false
            )
        }

        let runningMatchedIDs = Set(matchedDevices.filter(\.isRunningSomewhere).map(\.id))
        let anyRunning = !runningMatchedIDs.isEmpty
        guard anyRunning else {
            return EvaluationResult(
                matchedDeviceIDs: matchedIDs,
                anyMatchedDeviceRunningIO: false,
                isConfirmedOutputActive: false
            )
        }

        // Confirm at least one process has active OUTPUT streams routed unambiguously to the headset.
        let confirmed = processes.contains { proc in
            guard proc.isRunningOutput, let outputDevices = proc.outputDeviceIDs, !outputDevices.isEmpty else {
                return false
            }
            // Reject ambiguous multi-device output routes containing a non-headset device.
            let targetsOnlyMatchedHeadset = outputDevices.allSatisfy { matchedIDs.contains($0) }
            let hitsRunningMatchedDevice = outputDevices.contains { runningMatchedIDs.contains($0) }
            return targetsOnlyMatchedHeadset && hitsRunningMatchedDevice
        }

        return EvaluationResult(
            matchedDeviceIDs: matchedIDs,
            anyMatchedDeviceRunningIO: anyRunning,
            isConfirmedOutputActive: confirmed
        )
    }
}

// MARK: - Efficient Output Monitor

/// Monitors active CoreAudio output to a specific connected Bluetooth headset.
///
/// Efficiency & lifecycle guarantees:
/// - 0 listeners attached when stopped, disconnected, paused, opted out, sleeping, or unsupported.
/// - While headset is connected and idle, attaches only `kAudioHardwarePropertyDevices` + per-headset
///   `kAudioDevicePropertyDeviceIsRunningSomewhere` (zero per-process listeners while idle).
/// - Attaches process listeners only while the matched headset's HAL IO is actually running, and detaches
///   them immediately when IO stops.
/// - Generation token drops any stale queued callbacks after teardown or target switch.
@MainActor
final class CoreAudioOutputMonitor {
    private let backend: any CoreAudioSystemBackend
    private let queue: DispatchQueue
    private let worker: Worker

    private(set) var supportStatus: HistorySupportStatus
    private(set) var isMonitoring = false
    private(set) var isOutputActive = false
    private var generation: UInt64 = 0

    var onOutputActivityChange: ((Bool) -> Void)?

    init(
        backend: any CoreAudioSystemBackend = LiveCoreAudioBackend(),
        queue: DispatchQueue = DispatchQueue(label: "dev.sarzgit.muffle.coreaudio-monitor", qos: .utility)
    ) {
        self.backend = backend
        self.queue = queue
        self.supportStatus = backend.checkOutputActivitySupport()
        self.worker = Worker(backend: backend, queue: queue)
    }

    var activeListenerCount: Int {
        worker.activeListenerCount
    }

    func refreshSupportStatus() -> HistorySupportStatus {
        supportStatus = backend.checkOutputActivitySupport()
        return supportStatus
    }

    /// Starts monitoring output activity for the given raw Bluetooth address (kept only in memory).
    func start(rawBluetoothAddress: String) {
        supportStatus = backend.checkOutputActivitySupport()
        guard supportStatus.isSupported else {
            stop()
            return
        }
        guard let normalized = DeviceIdentity.normalizeBluetoothAddress(rawBluetoothAddress) else {
            stop()
            return
        }

        generation &+= 1
        let activeGen = generation
        isMonitoring = true
        isOutputActive = false

        worker.start(normalizedAddress: normalized, generation: activeGen) { [weak self] callbackGen, active in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Reject stale queued callbacks after teardown, pause, disconnect, or device switch.
                guard self.isMonitoring, self.generation == callbackGen else { return }
                guard self.isOutputActive != active else { return }
                self.isOutputActive = active
                self.onOutputActivityChange?(active)
            }
        }
    }

    /// Stops all monitoring, removes every CoreAudio listener, and invalidates queued callbacks.
    func stop() {
        generation &+= 1
        let wasActive = isOutputActive
        isMonitoring = false
        isOutputActive = false
        worker.stop()
        if wasActive {
            onOutputActivityChange?(false)
        }
    }

    /// Re-evaluates the route immediately on the monitor queue (used after wake or explicit revalidation).
    func revalidate() {
        guard isMonitoring else { return }
        worker.revalidate()
    }

    /// Internal serial-queue worker that owns CoreAudio listener tokens.
    private final class Worker: @unchecked Sendable {
        private let backend: any CoreAudioSystemBackend
        private let queue: DispatchQueue

        private let countLock = NSLock()
        private var _listenerCount = 0

        // Serialized exclusively on `queue`:
        private var activeGeneration: UInt64 = 0
        private var targetAddress: String?
        private var onChange: (@Sendable (UInt64, Bool) -> Void)?
        private var lastReportedActive: Bool?

        private var devicesListToken: CoreAudioListenerToken?
        private var deviceRunningTokens: [AudioDeviceID: CoreAudioListenerToken] = [:]
        private var processListToken: CoreAudioListenerToken?
        private var processTokens: [AudioObjectID: [CoreAudioListenerToken]] = [:]

        init(backend: any CoreAudioSystemBackend, queue: DispatchQueue) {
            self.backend = backend
            self.queue = queue
        }

        var activeListenerCount: Int {
            countLock.lock()
            defer { countLock.unlock() }
            return _listenerCount
        }

        private func updateListenerCountLocked() {
            let total = (devicesListToken != nil ? 1 : 0)
                + deviceRunningTokens.count
                + (processListToken != nil ? 1 : 0)
                + processTokens.values.reduce(0) { $0 + $1.count }
            countLock.lock()
            _listenerCount = total
            countLock.unlock()
        }

        func start(
            normalizedAddress: String,
            generation: UInt64,
            onChange: @escaping @Sendable (UInt64, Bool) -> Void
        ) {
            queue.sync {
                teardownLocked()
                self.activeGeneration = generation
                self.targetAddress = normalizedAddress
                self.onChange = onChange
                self.lastReportedActive = nil

                let gen = generation
                self.devicesListToken = backend.addListener(
                    objectID: AudioObjectID(kAudioObjectSystemObject),
                    selector: kAudioHardwarePropertyDevices,
                    scope: kAudioObjectPropertyScopeGlobal,
                    queue: queue
                ) { [weak self] in
                    self?.evaluateIfCurrentLocked(generation: gen)
                }

                evaluateIfCurrentLocked(generation: gen)
                updateListenerCountLocked()
            }
        }

        func stop() {
            queue.sync {
                activeGeneration &+= 1
                teardownLocked()
                updateListenerCountLocked()
            }
        }

        func revalidate() {
            queue.sync {
                guard targetAddress != nil else { return }
                evaluateIfCurrentLocked(generation: activeGeneration)
                updateListenerCountLocked()
            }
        }

        private func evaluateIfCurrentLocked(generation: UInt64) {
            guard generation == activeGeneration, let address = targetAddress else { return }

            let devices = backend.allDevices()

            // First find matched Bluetooth output devices so we can keep per-device IO listeners exact.
            let matchedDevices = devices.filter {
                $0.isBluetoothTransport
                    && $0.outputStreamCount > 0
                    && DeviceIdentity.uid($0.uid, matchesNormalizedAddress: address)
            }
            let matchedIDs = Set(matchedDevices.map(\.id))
            syncDeviceListenersLocked(matchedIDs: matchedIDs, generation: generation)

            let anyRunning = matchedDevices.contains(where: \.isRunningSomewhere)

            let processInfos: [CoreAudioProcessOutputInfo]
            if anyRunning {
                // Attach process listeners ONLY while the matched headset has active HAL IO.
                attachProcessListListenerIfNeededLocked(generation: generation)
                let processIDs = backend.allProcessObjects()
                syncProcessListenersLocked(processIDs: Set(processIDs), generation: generation)
                processInfos = processIDs.compactMap { backend.processOutputInfo(for: $0) }
            } else {
                // Headset is idle: zero per-process listeners, zero unrelated wakeups.
                detachAllProcessListenersLocked()
                processInfos = []
            }

            let evaluation = CoreAudioRouteEvaluator.evaluate(
                normalizedBluetoothAddress: address,
                devices: devices,
                processes: processInfos
            )

            updateListenerCountLocked()

            if lastReportedActive != evaluation.isConfirmedOutputActive {
                lastReportedActive = evaluation.isConfirmedOutputActive
                onChange?(generation, evaluation.isConfirmedOutputActive)
            }
        }

        private func syncDeviceListenersLocked(matchedIDs: Set<AudioDeviceID>, generation: UInt64) {
            for (deviceID, token) in deviceRunningTokens where !matchedIDs.contains(deviceID) {
                backend.removeListener(token)
                deviceRunningTokens.removeValue(forKey: deviceID)
            }
            for deviceID in matchedIDs where deviceRunningTokens[deviceID] == nil {
                let token = backend.addListener(
                    objectID: deviceID,
                    selector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                    scope: kAudioObjectPropertyScopeGlobal,
                    queue: queue,
                    handler: { [weak self] in
                        self?.evaluateIfCurrentLocked(generation: generation)
                    }
                )
                if let token {
                    deviceRunningTokens[deviceID] = token
                }
            }
        }

        private func attachProcessListListenerIfNeededLocked(generation: UInt64) {
            guard processListToken == nil else { return }
            processListToken = backend.addListener(
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyProcessObjectList,
                scope: kAudioObjectPropertyScopeGlobal,
                queue: queue
            ) { [weak self] in
                self?.evaluateIfCurrentLocked(generation: generation)
            }
        }

        private func syncProcessListenersLocked(processIDs: Set<AudioObjectID>, generation: UInt64) {
            for (procID, tokens) in processTokens where !processIDs.contains(procID) {
                for token in tokens { backend.removeListener(token) }
                processTokens.removeValue(forKey: procID)
            }
            for procID in processIDs where processTokens[procID] == nil {
                var added: [CoreAudioListenerToken] = []
                if let t1 = backend.addListener(
                    objectID: procID,
                    selector: kAudioProcessPropertyIsRunningOutput,
                    scope: kAudioObjectPropertyScopeGlobal,
                    queue: queue,
                    handler: { [weak self] in
                        self?.evaluateIfCurrentLocked(generation: generation)
                    }
                ) {
                    added.append(t1)
                }
                if let t2 = backend.addListener(
                    objectID: procID,
                    selector: kAudioProcessPropertyDevices,
                    scope: kAudioObjectPropertyScopeOutput,
                    queue: queue,
                    handler: { [weak self] in
                        self?.evaluateIfCurrentLocked(generation: generation)
                    }
                ) {
                    added.append(t2)
                }
                if !added.isEmpty {
                    processTokens[procID] = added
                }
            }
        }

        private func detachAllProcessListenersLocked() {
            if let token = processListToken {
                backend.removeListener(token)
                processListToken = nil
            }
            for (_, tokens) in processTokens {
                for token in tokens { backend.removeListener(token) }
            }
            processTokens.removeAll()
        }

        private func teardownLocked() {
            targetAddress = nil
            onChange = nil
            lastReportedActive = nil

            if let token = devicesListToken {
                backend.removeListener(token)
                devicesListToken = nil
            }
            for (_, token) in deviceRunningTokens {
                backend.removeListener(token)
            }
            deviceRunningTokens.removeAll()
            detachAllProcessListenersLocked()
        }
    }
}
