import Foundation
@preconcurrency import IOBluetooth
import MuffleWire
import os

/// Raw bytes in and out, for diagnosing headset behaviour. Off by default: it records headset settings.
/// Turn on with `defaults write dev.sarzgit.muffle LogTraffic -bool true`, then read with
/// `log show --predicate 'subsystem == "dev.sarzgit.muffle"'`.
private let traffic = Logger(subsystem: "dev.sarzgit.muffle", category: "traffic")

func logTraffic(_ direction: String, _ bytes: [UInt8], defaults: UserDefaults = .standard,
                write: (String) -> Void = { traffic.notice("\($0, privacy: .public)") }) {
    guard defaults.bool(forKey: "LogTraffic") else { return }
    write("\(direction) \(hexString(bytes))")
}

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
}

public enum HeadsetError: Error, Equatable, Sendable, CustomStringConvertible {
    case noHeadphones
    case bluetoothDenied
    case busy
    case lockUnavailable
    case openFailed(Int32)
    /// The system reported success but returned no channel.
    case channelMissing
    case handshakeFailed
    /// Sony headphones Muffle can't control yet. The name is the model when the headphones reported
    /// it, otherwise the Bluetooth name. Older-protocol models are never opened.
    case notSupported(String)
    case timedOut
    case disconnected
    case refused(WireError)
    case notConfirmed

    package static let verifiedModelsMessage: String = {
        let names = DeviceProfile.known.filter { $0.status == .verified }.map(\.id)
        return "Verified on \(names.formatted(.list(type: .and)))."
    }()

    public var description: String {
        switch self {
        case .noHeadphones: return "No connected headphones with the control service. Connect them for audio first."
        case .bluetoothDenied:
            return "Bluetooth access is off for Muffle. Turn it on in System Settings > Privacy & Security > Bluetooth."
        case .lockUnavailable: return "Could not access Muffle’s control lock in Application Support."
        case .busy: return "Another Muffle process (app or CLI) is already talking to the headphones."
        case .openFailed(let code):
            return String(format: "Couldn't open the control channel (0x%08X). Close other headphone apps "
                + "(including Sound Connect on your phone), "
                + "and check Bluetooth permission in System Settings > Privacy & Security.", UInt32(bitPattern: code))
        case .channelMissing: return "macOS reported the control channel open but returned no channel."
        case .handshakeFailed: return "The headphones didn't answer the handshake as expected."
        case .notSupported(let model): return "\(model) isn't supported yet. \(Self.verifiedModelsMessage)"
        case .timedOut: return "The headphones stopped answering."
        case .disconnected: return "The control channel closed."
        case .refused(let error): return "Refused by the safety gate: \(error)"
        case .notConfirmed: return "The headphones didn't confirm the change."
        }
    }
}

/// One open control channel: RFCOMM bytes in and out, driven by a `Conversation`.
///
/// Everything runs on the main actor. IOBluetooth calls the delegate on the run loop of the thread
/// that opened the channel, which is the main thread here, so callbacks, timers and requests are
/// naturally serialized. Callback bytes are copied before the callback returns.
@MainActor
public final class HeadsetSession: NSObject {
    public private(set) var state = HeadsetState()
    public let deviceName: String
    public let address: String
    /// The model's command profile. `discovery` until the headphones have identified themselves.
    public var profile: DeviceProfile { conversation.profile }

    /// Called whenever `state` changes, from replies or notifications.
    public var onStateChange: ((HeadsetState) -> Void)?
    /// Called once when the channel closes or breaks. The session is finished after this.
    public var onClose: ((HeadsetError) -> Void)?

    private let control = HeadsetCoordinator()
    public var coordinator: HeadsetCoordinator? { control }

    private let device: IOBluetoothDevice
    private let channelID: BluetoothRFCOMMChannelID
    /// Channel, timer and lock. Released together by `finish`, or by the holder's deinit if the
    /// session is dropped without being closed.
    private let resources = ChannelResources()
    private var conversation = Conversation()
    private var waiting: [Conversation.RequestID: (Result<Packet?, Error>) -> Void] = [:]
    private var opening: CheckedContinuation<OpenOutcome, Never>?
    private var closed = false
    /// After a timed-out open the system may still connect. Until it confirms the channel is closed,
    /// the session keeps the channel, its delegate role and the lock, and holds itself alive here,
    /// then closes any late success.
    private var drainingOpen = false
    private var openInProgress = false
    private enum OpenOutcome {
        /// A definite status returned by `openRFCOMMChannelAsync` or `rfcommChannelOpenComplete`.
        case completed(IOReturn)
        /// Our own open timer fired before the system answered; the channel may still connect late.
        case timedOut
        /// The open call reported success but handed back no channel handle.
        case missingChannel
    }
    private static var draining: [ObjectIdentifier: HeadsetSession] = [:]
    /// Longest Muffle waits for that confirmation before letting go anyway.
    static let drainTimeout: Duration = .seconds(20)
    /// After the system itself reported a failed open, a late connection is unlikely but not ruled
    /// out (an "is not open" channel may still be opening), so the channel is still drained, briefly.
    static let failedOpenDrainTimeout: Duration = .seconds(3)

    /// How long to wait for the headphones to accept the channel.
    static let openTimeout: Duration = .seconds(10)

    private init(device: IOBluetoothDevice, channel: BluetoothRFCOMMChannelID) {
        self.device = device
        self.channelID = channel
        self.deviceName = device.name ?? "Headphones"
        self.address = device.addressString ?? ""
        super.init()
        control.useHardwareRestorePolicy()
        control.idle = { [weak self] in
            guard let self else { return false }
            return !closed && !conversation.isBroken && waiting.isEmpty && conversation.pendingCount == 0
        }
        control.incompleteFrame = { [weak self] in self?.conversation.incompleteFrame ?? true }
        control.send = { [weak self] request, completion in
            guard let self, !closed else { return completion(.failure(HeadsetError.disconnected)) }
            enqueue(request, completion: completion)
        }
    }

    /// Finds the connected headphones, opens the control channel, identifies the model and reads
    /// everything its profile allows.
    ///
    /// Nothing but the hello, model and firmware reads is sent until the headphones have proved they
    /// speak the v2 protocol (an exact eight-byte hello reply) and named a model Muffle has a profile for.
    public static func open(device: IOBluetoothDevice? = nil, forPanel: Bool = false) async throws -> HeadsetSession {
        try await open(device: device, mode: forPanel ? .panel : .full)
    }

    /// The CLI prints each probe reply as it arrives. Reading the full profile here would
    /// repeat every request and swallow the first failed read before it could be diagnosed.
    package static func openForProbe() async throws -> HeadsetSession {
        try await open(device: nil, mode: .probe)
    }

    private enum OpenMode { case panel, full, probe }

    private static func open(device: IOBluetoothDevice?, mode: OpenMode) async throws -> HeadsetSession {
        guard await BluetoothPermission.ensure() == .allowed else { throw HeadsetError.bluetoothDenied }
        let devices = device.map { $0.isConnected() ? [$0] : [] } ?? HeadphoneFinder.connectedAudioDevices()
        return try await HeadphoneFinder.firstAvailable(
            devices.map { ($0, HeadphoneFinder.family(of: $0)) },
            name: { $0.name ?? "These headphones" }, resolve: HeadphoneFinder.resolve
        ) { device, channel in
            // A failed open can still own the lock until its channel finishes draining.
            if !Self.draining.isEmpty { await Self.waitForDrains() }
            let session = HeadsetSession(device: device, channel: channel)
            do {
                try await session.openChannel()
                try await session.identify()
                switch mode {
                case .full: try await session.refresh()
                case .panel: try await session.refreshForPanel()
                case .probe: break
                }
                return session
            } catch {
                session.close()
                throw error
            }
        }
    }

    /// The gate stays in discovery mode through both identification reads.
    private func identify() async throws {
        let (helloQuery, modelQuery) = (DeviceProfile.identifySequence[0], DeviceProfile.identifySequence[1])
        let hello = try await perform(.read(helloQuery))
        guard let hello, Handshake.isV2Reply(hello.body) else { throw HeadsetError.handshakeFailed }
        let reply = try await perform(.read(modelQuery))
        guard let reply, let model = ModelName.parse(body: reply.body) else { throw HeadsetError.handshakeFailed }
        guard let profile = DeviceProfile.profile(forModel: model) else { throw HeadsetError.notSupported(model) }
        conversation.profile = profile
    }

    /// Opens the control channel asynchronously and waits for the headphones to accept it.
    ///
    /// Not `openRFCOMMChannelSync`: on macOS 27 it returns "timed out" within a millisecond when called
    /// from Swift concurrency on the main actor, while the system goes on to connect anyway. That
    /// channel then has no owner and blocks the headphones' only control slot until their link drops.
    /// With the async call Muffle always holds the channel object, so a failure can close it.
    private func openChannel() async throws {
        try resources.lock.acquire()
        // While the open is in flight, `finish` must not release the lock: the channel handle only
        // arrives when the call returns, and it has to be closed before anyone else may open.
        openInProgress = true
        defer { openInProgress = false }

        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.openTimeout)
            self?.opened(.timedOut)
        }
        // The waiter is installed before the open starts, so callbacks delivered during the call
        // (open complete, or closed) are never lost.
        let outcome = await withCheckedContinuation { continuation in
            opening = continuation
            var handle: IOBluetoothRFCOMMChannel?
            let started = device.openRFCOMMChannelAsync(&handle, withChannelID: channelID, delegate: self)
            if let handle { resources.channel = handle }
            if started != kIOReturnSuccess {
                opened(.completed(started))
            } else if resources.channel == nil {
                opened(.missingChannel)
            } else if resources.channel?.isOpen() == true {
                opened(.completed(kIOReturnSuccess))  // already open: no further notification comes
            }
        }
        timeout.cancel()

        if closed {
            // Closed during the open: close the handle, then release the lock.
            resources.tearDown()
            throw HeadsetError.disconnected
        }
        switch outcome {
        case .missingChannel:
            resources.tearDown()
            throw HeadsetError.channelMissing
        case .timedOut:
            if resources.channel == nil {
                resources.tearDown()
            } else {
                abandonOpen(.openFailed(kIOReturnTimeout))
            }
            throw HeadsetError.openFailed(kIOReturnTimeout)
        case .completed(let status) where status != kIOReturnSuccess:
            if resources.channel == nil {
                // No channel was ever created, so nothing can connect later: release the lock now.
                resources.tearDown()
            } else {
                // The system reported a failure, but a channel object exists and could in principle
                // still finish opening. Keep owning it, but only briefly, so "Try again" works soon.
                abandonOpen(.openFailed(status), drainFor: Self.failedOpenDrainTimeout)
            }
            throw HeadsetError.openFailed(status)
        case .completed:
            break
        }

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        resources.timer = timer
    }

    private func opened(_ outcome: OpenOutcome) {
        opening?.resume(returning: outcome)
        opening = nil
    }

    /// The open timed out or failed with a channel object in hand. Ask the channel to close but keep
    /// owning it (and the lock) until the system confirms or `drainFor` passes, so a connection that
    /// completes late is closed instead of stranding the slot.
    private func abandonOpen(_ reason: HeadsetError, drainFor: Duration = drainTimeout) {
        guard !closed else { return }
        closed = true
        drainingOpen = true
        Self.draining[ObjectIdentifier(self)] = self
        resources.channel?.close()
        onClose?(reason)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: drainFor)
            self?.finishDraining()
        }
    }

    /// Waits, at most `drainTimeout`, until every abandoned open has been closed. A process that is
    /// about to exit calls this so a connection completing late is closed rather than left behind.
    public static func waitForDrains() async {
        let deadline = ContinuousClock.now + drainTimeout + .seconds(1)
        while !draining.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func finishDraining() {
        guard drainingOpen else { return }
        drainingOpen = false
        resources.tearDown()
        Self.draining[ObjectIdentifier(self)] = nil
    }

    // MARK: - Requests

    /// Sends one request through the queue and waits for its ACK or reply.
    @discardableResult
    public func perform(_ request: Request) async throws -> Packet? {
        if closed { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        // Raw requests cannot bypass the live ULT mode check or write confirmation.
        if profile == .ultWear, request.reply == nil, let opcode = request.body.first {
            throw HeadsetError.refused(.malformedCommand(opcode))
        }
        return try await withCheckedThrowingContinuation { continuation in
            enqueue(request) { continuation.resume(with: $0) }
        }
    }

    private func enqueue(_ request: Request, completion: @escaping HeadsetCoordinator.Completion) {
        let (id, events) = conversation.enqueue(request, now: Self.clock())
        waiting[id] = completion
        run(events)
    }

    /// Enqueues every request into `Conversation` up front so the next frame leaves the Mac
    /// synchronously inside the previous reply's RFCOMM callback (strictly one request in flight,
    /// zero async hop delay between reads).
    private func performBatch(_ requests: [Request]) async throws {
        guard !requests.isEmpty else { return }
        if closed { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var remaining = requests.count
            var settled = false
            for request in requests {
                if closed || settled {
                    if !settled {
                        settled = true
                        continuation.resume(throwing: HeadsetError.disconnected)
                    }
                    return
                }
                let (id, events) = conversation.enqueue(request, now: Self.clock())
                waiting[id] = { result in
                    if settled { return }
                    switch result {
                    case .success:
                        remaining -= 1
                        if remaining == 0 {
                            settled = true
                            continuation.resume()
                        }
                    case .failure(let error):
                        settled = true
                        continuation.resume(throwing: error)
                    }
                }
                run(events)
            }
        }
    }

    /// Enqueues a setter and its confirmation read together so the read leaves synchronously
    /// inside the setter's ACK callback (strictly one request in flight, zero async hop).
    private func performWriteAndRead(_ writeBody: [UInt8], confirm readBody: [UInt8]) async throws -> Packet? {
        if closed { throw HeadsetError.disconnected }
        guard !control.reserved else { throw ActionFailure.busy }
        return try await withCheckedThrowingContinuation { continuation in
            var settled = false
            let (writeID, writeEvents) = conversation.enqueue(.write(writeBody), now: Self.clock())
            waiting[writeID] = { result in
                if settled { return }
                if case .failure(let error) = result {
                    settled = true
                    continuation.resume(throwing: error)
                }
            }
            run(writeEvents)
            if closed || settled { return }
            let (readID, readEvents) = conversation.enqueue(.read(readBody), now: Self.clock())
            waiting[readID] = { result in
                if settled { return }
                settled = true
                continuation.resume(with: result)
            }
            run(readEvents)
        }
    }

    /// Re-reads everything the profile covers.
    public func refresh() async throws {
        try await performBatch(profile.refreshReads)
    }

    /// Fast initial refresh for the menu bar panel: uses cached static EQ metadata when available
    /// so only the live state reads block first paint, then refreshes static metadata and firmware
    /// in the background right after the panel appears.
    private func refreshForPanel() async throws {
        // Only this connection's advertised presets may authorize ULT writes.
        if profile == .ultWear { return try await refresh() }
        let reads = profile.refreshReads
        let needsFrequencies = reads.contains { $0.body == Equalizer.frequencyQuery }
        let cached = StaticHeadsetCache.load(address: address, profile: profile, needsFrequencies: needsFrequencies)
        if let cached {
            state.equalizerCapability = cached.equalizerCapability
            state.bandFrequencies = cached.bandFrequencies
            state.firmware = cached.firmware
        }

        var primary: [Request] = []
        var deferred: [Request] = []
        for request in reads where request.body != SpeakToChat.query {
            let metadata = request.body == Equalizer.describeQuery || request.body == Equalizer.frequencyQuery
            if request.body == Firmware.query || (cached != nil && metadata) {
                deferred.append(request)
            } else {
                primary.append(request)
            }
        }
        try await performBatch(primary)
        if cached == nil {
            StaticHeadsetCache.save(state: state, address: address, profile: profile)
        }

        if !deferred.isEmpty {
            control.refresh(.metadata) { [weak self] in
                guard let self, !self.closed else { return }
                try? await self.performBatch(deferred)
                if !self.closed {
                    StaticHeadsetCache.save(state: self.state, address: self.address, profile: self.profile)
                }
            }
        }
    }

    /// Re-reads battery and codec, which change on their own.
    public func refreshLive() async throws {
        let live = profile.refreshReads.filter { [0x22, 0x12].contains($0.body[0]) }
        try await performBatch(live)
    }

    public func refreshBattery() async throws {
        guard profile == .wh1000xm6 else { return }
        try await perform(.read(Battery.query))
    }

    // MARK: - Setters. Each writes, then confirms with a fresh read.

    public func setNoise(_ target: NoiseControl) async throws {
        guard let subType = profile.noiseSubType else { throw HeadsetError.refused(.malformedCommand(0x68)) }
        if profile == .ultWear, state.noise == nil { throw HeadsetError.notConfirmed }
        let reply = try await performWriteAndRead(target.command(subType: subType), confirm: [0x66, subType])
        // The reply must decode; then compare `state`, which holds the newest frame on the wire.
        guard let reply, Self.confirmsNoise(reply.body, target: target, profile: profile, latest: state)
        else { throw HeadsetError.notConfirmed }
    }

    package static func presetCode(_ text: String, capability: EqualizerCapability?) -> UInt8? {
        guard let presets = capability?.presets else { return nil }
        if let named = presets.first(where: { $0.name.lowercased() == text.lowercased() }) { return named.code }
        let digits = text.lowercased().hasPrefix("0x") ? String(text.dropFirst(2)) : text
        guard let code = UInt8(digits, radix: 16), presets.contains(where: { $0.code == code }) else { return nil }
        return code
    }

    public func selectPreset(_ code: UInt8) async throws {
        if profile == .ultWear { return try await setULTEqualizer(preset: code, bands: nil) }
        guard state.equalizerCapability?.presets.contains(where: { $0.code == code }) == true else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        let reply = try await performWriteAndRead(Equalizer.selectPreset(code), confirm: Equalizer.query)
        guard let reply, EqualizerSetting(body: reply.body, center: center) != nil,
              state.equalizer?.preset == code
        else { throw HeadsetError.notConfirmed }
    }

    /// Writes a manual curve (preset A0) in dB.
    public func setManualCurve(_ decibels: [Int]) async throws {
        if profile == .ultWear { return try await setULTEqualizer(preset: Equalizer.manualPreset, bands: decibels) }
        guard let layout = profile.equalizer, let command = Equalizer.manualCurve(decibels, layout: layout) else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        let reply = try await performWriteAndRead(command, confirm: Equalizer.query)
        let expected = decibels.map { min(max($0, -center), center) }
        guard let reply, EqualizerSetting(body: reply.body, center: center) != nil,
              let now = state.equalizer, now.preset == Equalizer.manualPreset, now.bands == expected
        else { throw HeadsetError.notConfirmed }
    }

    private func setULTEqualizer(preset: UInt8, bands: [Int]?) async throws {
        let edit = ULTEqualizerEdit(preset: preset, bands: bands, droppedFrames: conversation.droppedFrames)
        let current = try await perform(.read(Equalizer.ultQuery))
        // A queued write could undo a button press while another request is in flight.
        let command = try edit.command(after: current, state: state, link: conversation)
        let reply = try await performWriteAndRead(command, confirm: Equalizer.ultQuery)
        guard edit.confirmed(reply, state: state, mode: command[3], link: conversation) else { throw HeadsetError.notConfirmed }
    }

    public func setDSEE(_ enabled: Bool) async throws {
        guard profile.hasDSEE else { throw HeadsetError.refused(.malformedCommand(0xE8)) }
        let reply = try await performWriteAndRead(DSEE.command(enabled: enabled), confirm: DSEE.query)
        guard let reply, DSEE.isEnabled(body: reply.body) != nil, state.dsee == enabled else {
            throw HeadsetError.notConfirmed
        }
    }

    public func close() {
        finish(.disconnected)
    }

    /// True once the channel has closed, for whatever reason. A closed session never reopens.
    public var isClosed: Bool { closed }

    // MARK: - Internals

    private var center: Int { state.equalizerCapability?.center ?? profile.equalizer.map { Int($0.maxLevel) / 2 } ?? 6 }

    static func confirmsNoise(_ body: [UInt8], target: NoiseControl, profile: DeviceProfile, latest: HeadsetState) -> Bool {
        guard let type = profile.noiseSubType, let reported = NoiseControl(body: body, subType: type),
              let now = latest.noise, matches(now, target) else { return false }
        guard profile == .ultWear else { return true }
        guard body.count == 7, matches(reported, target) else { return false }
        return target.mode != .ambient || (Int(body[6]) == target.ambientLevel && latest.ultAmbientLevel == body[6])
    }

    /// Off and Noise Cancelling don't use the ambient level or Focus on Voice; confirm on mode alone.
    static func matches(_ actual: NoiseControl, _ target: NoiseControl) -> Bool {
        guard actual.mode == target.mode else { return false }
        switch target.mode {
        case .off, .noiseCancelling: return true
        case .ambient: return actual.ambientLevel == target.ambientLevel && actual.focusOnVoice == target.focusOnVoice
        }
    }

    private static func clock() -> Double { ProcessInfo.processInfo.systemUptime }

    private func tick() {
        run(conversation.tick(now: Self.clock()))
    }

    private func received(_ bytes: [UInt8]) {
        // Raw, before decoding: ACKs, duplicates and frames the decoder drops all show up.
        logTraffic("in ", bytes)
        let dropped = conversation.droppedFrames
        let events = conversation.receiveObserved(bytes, now: Self.clock(), observe: control.observe)
        if conversation.droppedFrames != dropped { control.corruptFrame() }
        run(events)
    }

    private func run(_ events: [Conversation.Event]) {
        defer { control.didSettle() }
        for event in events {
            // A callback below may close the session; nothing after that point may run.
            if closed { return }
            switch event {
            case .write(let bytes):
                write(bytes)
            case .finished(let id, let result):
                guard let completion = waiting.removeValue(forKey: id) else { continue }
                switch result {
                case .success(let packet): completion(.success(packet))
                case .failure(.refused(let error)): completion(.failure(HeadsetError.refused(error)))
                case .failure(.timedOut): completion(.failure(HeadsetError.timedOut))
                case .failure(.disconnected): completion(.failure(HeadsetError.disconnected))
                }
            case .received(let packet):
                absorb(packet)
            case .broken:
                finish(.timedOut)
            }
        }
    }

    private func absorb(_ packet: Packet) {
        if profile == .wh1000xm6 { control.received(packet) }
        if state.apply(packet, profile: profile) { onStateChange?(state) }
    }

    private func write(_ bytes: [UInt8]) {
        guard let channel = resources.channel, !closed else { return }
        logTraffic("out", bytes)
        var buffer = bytes
        // Non-blocking write so sending commands and ACKs never stalls the main thread on RFCOMM I/O.
        let result = buffer.withUnsafeMutableBytes { raw in
            channel.writeAsync(raw.baseAddress, length: UInt16(raw.count), refcon: nil)
        }
        if result != kIOReturnSuccess {
            traffic.error("write failed: \(String(format: "0x%08X", result), privacy: .public)")
            finish(.disconnected)
        }
    }

    private func finish(_ reason: HeadsetError) {
        guard !closed else { return }
        closed = true
        control.close()
        opened(.completed(kIOReturnAborted))
        let pending = conversation.disconnect()
        if !openInProgress { resources.tearDown() }  // otherwise openChannel tears down after the call returns
        // Fail anything still waiting with the real reason.
        for event in pending {
            if case .finished(let id, _) = event { waiting.removeValue(forKey: id)?(.failure(reason)) }
        }
        for completion in waiting.values { completion(.failure(reason)) }
        waiting.removeAll()
        onClose?(reason)
    }
}

extension HeadsetSession: IOBluetoothRFCOMMChannelDelegate {
    nonisolated public func rfcommChannelData(
        _ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int
    ) {
        guard let dataPointer, dataLength > 0 else { return }
        let bytes = Array(UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        MainActor.assumeIsolated { self.received(bytes) }
    }

    nonisolated public func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            if self.drainingOpen {
                // Connected after Muffle gave up: close it now; `rfcommChannelClosed` finishes the drain.
                if error == kIOReturnSuccess { self.resources.channel?.close() } else { self.finishDraining() }
                return
            }
            self.opened(.completed(error))
        }
    }

    nonisolated public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        MainActor.assumeIsolated {
            if self.drainingOpen { return self.finishDraining() }
            self.opened(.completed(kIOReturnNotOpen))
            self.finish(.disconnected)
        }
    }

    nonisolated public func rfcommChannelWriteComplete(
        _ rfcommChannel: IOBluetoothRFCOMMChannel!, refcon: UnsafeMutableRawPointer!, status error: IOReturn
    ) {
        guard error != kIOReturnSuccess else { return }
        MainActor.assumeIsolated {
            traffic.error("async write failed: \(String(format: "0x%08X", error), privacy: .public)")
            self.finish(.disconnected)
        }
    }
}

/// Checks both the fresh read and the latest state, which may already include a newer notification.
struct ULTEqualizerEdit {
    let preset: UInt8
    let bands: [Int]?
    let droppedFrames: Int

    // Even a valid read can share a Bluetooth callback with a lost ULT button notification.
    private func intact(_ link: Conversation) -> Bool {
        !link.isBroken && !link.incompleteFrame && link.droppedFrames == droppedFrames
    }

    private func report(_ packet: Packet?) -> EqualizerSetting? {
        guard let packet, packet.kind == .command, packet.opcode == 0x57 else { return nil }
        return EqualizerSetting(body: packet.body, center: 10, layout: .ultSixBand)
    }

    func command(after reply: Packet?, state: HeadsetState, link: Conversation) throws -> [UInt8] {
        guard intact(link), link.pendingCount == 0, let current = report(reply),
              let mode = current.ultMode, state.equalizer == current else {
            throw HeadsetError.notConfirmed
        }
        guard state.equalizerCapability?.presets.contains(where: { $0.code == preset }) == true,
              let command = Equalizer.ultCommand(preset: preset, bands: bands, mode: mode) else {
            throw HeadsetError.refused(.malformedCommand(0x58))
        }
        return command
    }

    func confirmed(_ reply: Packet?, state: HeadsetState, mode: UInt8, link: Conversation) -> Bool {
        guard intact(link), let value = report(reply), value == state.equalizer,
              value.ultMode == mode, value.preset == preset else {
            return false
        }
        return bands == nil || value.bands == bands
    }
}

/// Caches static per-headset metadata (EQ preset table, band frequencies, firmware) so repeat panel
/// opens skip the largest Bluetooth reads before showing controls, then refresh them in the background.
struct StaticHeadsetCache: Codable, Equatable {
    var equalizerCapability: EqualizerCapability?
    var bandFrequencies: [Int]?
    var firmware: String?

    private static func key(address: String, profileID: String) -> String {
        "StaticHeadsetCache.v1.\(address).\(profileID)"
    }

    static func load(
        address: String, profile: DeviceProfile, needsFrequencies: Bool, defaults: UserDefaults = .standard
    ) -> StaticHeadsetCache? {
        guard !address.isEmpty, let layout = profile.equalizer else { return nil }
        guard let data = defaults.data(forKey: key(address: address, profileID: profile.id)),
              let cached = try? JSONDecoder().decode(StaticHeadsetCache.self, from: data)
        else { return nil }
        guard let capability = cached.equalizerCapability, capability.bandCount == layout.bandCount,
              capability.levelSteps == Int(layout.maxLevel) + 1 else { return nil }
        if needsFrequencies, cached.bandFrequencies?.count != layout.bandCount { return nil }
        return cached
    }

    static func save(state: HeadsetState, address: String, profile: DeviceProfile, defaults: UserDefaults = .standard) {
        guard !address.isEmpty, let capability = state.equalizerCapability else { return }
        let entry = StaticHeadsetCache(
            equalizerCapability: capability,
            bandFrequencies: state.bandFrequencies,
            firmware: state.firmware
        )
        if let data = try? JSONEncoder().encode(entry) {
            defaults.set(data, forKey: key(address: address, profileID: profile.id))
        }
    }
}

/// What an open session holds outside Swift's memory management: the RFCOMM channel, the tick timer
/// and the cross-process lock. `tearDown` is idempotent; `deinit` calls it so a session dropped without
/// `close()` still closes the channel and releases the lock, in that order.
final class ChannelResources {
    let lock = ChannelLock()
    var channel: IOBluetoothRFCOMMChannel?
    var timer: Timer?

    func tearDown() {
        timer?.invalidate()
        timer = nil
        if let channel {
            channel.setDelegate(nil)
            channel.close()
        }
        channel = nil
        lock.release()
    }

    deinit { tearDown() }
}
