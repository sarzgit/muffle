import Foundation
import MuffleWire
import Observation

/// Snapshot of transport integrity and noise-observation validity captured when an edit is accepted,
/// carried across `HeadsetModel` coalescing and `SessionEngine` setter queues so intervening wire
/// corruption or noise invalidation before submission always rejects stale edits (A10-S2-01, A10-S2-02, A10-S2-05).
public struct ControlAdmissionToken: Sendable, Equatable {
    let integrityEpoch: UInt64
    let droppedFrames: Int
    let malformedEpoch: UInt64
    let noiseInvalidationEpoch: UInt64

    package init(
        integrityEpoch: UInt64,
        droppedFrames: Int,
        malformedEpoch: UInt64,
        noiseInvalidationEpoch: UInt64
    ) {
        self.integrityEpoch = integrityEpoch
        self.droppedFrames = droppedFrames
        self.malformedEpoch = malformedEpoch
        self.noiseInvalidationEpoch = noiseInvalidationEpoch
    }
}

/// Snapshot of verified live EQ capability, revocation generations, and transport integrity captured
/// at the moment a user edit is accepted by `HeadsetModel`, carried across coalescing so intervening
/// revocation/regrant or transport corruption can never be forgotten before admission (A9-S2-01, A10-S2-01).
public struct EQAdmissionToken: Sendable, Equatable {
    public let preset: UInt8
    let allEpoch: UInt64
    let presetEpoch: UInt64
    let integrity: ControlAdmissionToken

    package init(
        preset: UInt8,
        allEpoch: UInt64,
        presetEpoch: UInt64,
        integrity: ControlAdmissionToken = ControlAdmissionToken(
            integrityEpoch: 0, droppedFrames: 0, malformedEpoch: 0, noiseInvalidationEpoch: 0
        )
    ) {
        self.preset = preset
        self.allEpoch = allEpoch
        self.presetEpoch = presetEpoch
        self.integrity = integrity
    }
}

/// What the model needs from an open session. `HeadsetSession` is the real one; tests use a fake.
@MainActor
public protocol HeadsetControl: AnyObject {
    var state: HeadsetState { get }
    var deviceName: String { get }
    var address: String { get }
    var coordinator: HeadsetCoordinator? { get }
    func refreshBattery() async throws
    var profile: DeviceProfile { get }
    var onStateChange: ((HeadsetState) -> Void)? { get set }
    var onClose: ((HeadsetError) -> Void)? { get set }
    /// True once closed. Checked after installing `onClose`, in case the close came first.
    var isClosed: Bool { get }
    func refreshLive() async throws
    func setNoise(_ target: NoiseControl) async throws
    func captureNoiseAdmission(target: NoiseControl, inheritsLevel: Bool) -> ControlAdmissionToken?
    func setNoise(_ target: NoiseControl, inheritsLevel: Bool, admission: ControlAdmissionToken) async throws
    func selectPreset(_ code: UInt8) async throws
    func setManualCurve(_ decibels: [Int]) async throws
    func captureEQAdmission(for preset: UInt8, manualCurve: [Int]?) -> EQAdmissionToken?
    func selectPreset(_ code: UInt8, admission: EQAdmissionToken) async throws
    func setManualCurve(_ decibels: [Int], admission: EQAdmissionToken) async throws
    func setDSEE(_ enabled: Bool) async throws
    func captureDSEEAdmission() -> ControlAdmissionToken?
    func setDSEE(_ enabled: Bool, admission: ControlAdmissionToken) async throws
    func close()
}

public extension HeadsetControl {
    var address: String { "" }
    var coordinator: HeadsetCoordinator? { nil }
    func refreshBattery() async throws { try await refreshLive() }
    func captureNoiseAdmission(target: NoiseControl, inheritsLevel: Bool) -> ControlAdmissionToken? {
        ControlAdmissionToken(integrityEpoch: 0, droppedFrames: 0, malformedEpoch: 0, noiseInvalidationEpoch: 0)
    }
    func setNoise(_ target: NoiseControl, inheritsLevel: Bool, admission: ControlAdmissionToken) async throws {
        try await setNoise(target)
    }
    func captureEQAdmission(for preset: UInt8, manualCurve: [Int]?) -> EQAdmissionToken? {
        EQAdmissionToken(preset: preset, allEpoch: 0, presetEpoch: 0)
    }
    func captureEQAdmission(for preset: UInt8) -> EQAdmissionToken? {
        captureEQAdmission(for: preset, manualCurve: nil)
    }
    func selectPreset(_ code: UInt8, admission: EQAdmissionToken) async throws {
        try await selectPreset(code)
    }
    func setManualCurve(_ decibels: [Int], admission: EQAdmissionToken) async throws {
        try await setManualCurve(decibels)
    }
    func captureDSEEAdmission() -> ControlAdmissionToken? {
        ControlAdmissionToken(integrityEpoch: 0, droppedFrames: 0, malformedEpoch: 0, noiseInvalidationEpoch: 0)
    }
    func setDSEE(_ enabled: Bool, admission: ControlAdmissionToken) async throws {
        try await setDSEE(enabled)
    }
}

extension HeadsetSession: HeadsetControl {}

/// The panel's state. Shows the headphones' real state, with the value being sent shown
/// optimistically until the headphones confirm it (or the real value comes back on failure).
@MainActor
@Observable
public final class HeadsetModel {
    public enum Connection: Equatable {
        case idle
        case connecting
        case connected
        case unavailable(String)
        /// Sony headphones Muffle found but can't control yet (model or Bluetooth name).
        case notSupported(String)
    }

    public private(set) var connection: Connection = .idle
    public private(set) var state = HeadsetState()
    // Fine-grained live state sub-properties (#32): each only mutates when its own value changes so
    // battery ticks never invalidate EQ, Scenes, Noise, or layout views.
    public private(set) var liveNoise: NoiseControl?
    public private(set) var liveEqualizer: EqualizerSetting?
    public private(set) var liveEqualizerCapability: EqualizerCapability?
    public private(set) var liveBandFrequencies: [Int]?
    public private(set) var liveDSEE: Bool?
    public private(set) var liveBattery: Battery?
    public private(set) var liveEarbuds: EarbudBattery?
    public private(set) var liveCodec: Codec?
    public private(set) var liveFirmware: String?
    public private(set) var deviceAddress: String?
    @ObservationIgnored public var onDeviceChange: ((String?) -> Void)?
    @ObservationIgnored public var onBatterySample: ((Battery) -> Void)?
    @ObservationIgnored public var onInvalidBatterySample: (() -> Void)?
    public private(set) var actionBusy = false
    public private(set) var quickListening = false
    public private(set) var controlRevision = 0
    public private(set) var quickListenNeedsRecovery = false
    /// Session generation and coordinator where Quick Listen was last interrupted after a write,
    /// ensuring recovery requires BOTH explicit acknowledgement AND a newly verified session (A9-S2-05).
    @ObservationIgnored private var quickListenFailedGeneration: Int?
    @ObservationIgnored private weak var quickListenFailedCoordinator: HeadsetCoordinator?
    @ObservationIgnored private var coordinator = HeadsetCoordinator()
    @ObservationIgnored private var action: HeadsetAction?
    @ObservationIgnored private var holdFailure: ActionFailure?
    @ObservationIgnored private var suppressTemporaryEcho = false

    /// Restore the most recent Ambient choice even if another mode reports a different voice flag.
    public private(set) var lastFocusOnVoice = false
    public private(set) var deviceName = "Headphones"
    public private(set) var profile = DeviceProfile.discovery
    /// Last failed change, shown briefly. Cleared by the next successful change.
    public private(set) var message: String?

    @ObservationIgnored private let opener: @MainActor () async throws -> any HeadsetControl
    @ObservationIgnored private var session: (any HeadsetControl)?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    /// Bumped on every new session, so work started for an old session never touches a new one.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var batteryEpoch = 0
    @ObservationIgnored private var bluetoothDenied = false
    /// A device connected while an attempt was already running. That attempt may have looked at the
    /// devices before the new one appeared, so one more background attempt follows if it fails.
    @ObservationIgnored private var followUpWanted = false

    /// One writer per control. A newer value replaces a queued one, so dragging a slider sends
    /// at most one write in flight plus the latest value, never a backlog.
    @ObservationIgnored private var pending: [Control: @MainActor (any HeadsetControl) async throws -> Void] = [:]
    @ObservationIgnored private var running: Set<Control> = []

    private enum Control: Hashable { case noise, equalizer, dsee }

    /// Last time state was freshly read from the headset; avoids redundant reads on rapid warm opens.
    @ObservationIgnored private var lastRefreshed: ContinuousClock.Instant?
    static let minRefreshInterval: Duration = .seconds(5)

    public init(opener: @escaping @MainActor () async throws -> any HeadsetControl = { try await HeadsetSession.open(forPanel: true) }) {
        self.opener = opener
    }

    public var isConnected: Bool { connection == .connected }

    /// Projection of control-only fields (noise, equalizer, DSEE) without reading battery, codec,
    /// or firmware so scene-match observation never re-runs on battery ticks (#32, #35).
    public var liveControlState: HeadsetState {
        var s = HeadsetState()
        s.noise = liveNoise
        s.equalizer = liveEqualizer
        s.dsee = liveDSEE
        return s
    }

    private func applyState(_ next: HeadsetState) {
        if state != next { state = next }
        if liveNoise != next.noise { liveNoise = next.noise }
        if liveEqualizer != next.equalizer { liveEqualizer = next.equalizer }
        if liveEqualizerCapability != next.equalizerCapability { liveEqualizerCapability = next.equalizerCapability }
        if liveBandFrequencies != next.bandFrequencies { liveBandFrequencies = next.bandFrequencies }
        if liveDSEE != next.dsee { liveDSEE = next.dsee }
        if liveBattery != next.battery { liveBattery = next.battery }
        if liveEarbuds != next.earbuds { liveEarbuds = next.earbuds }
        if liveCodec != next.codec { liveCodec = next.codec }
        if liveFirmware != next.firmware { liveFirmware = next.firmware }
    }

    private var isNotSupported: Bool {
        if case .notSupported = connection { return true }
        return false
    }

    // MARK: - Connection

    /// Connects if not already connected or connecting. Safe to call often.
    ///
    /// Pass `background: true` for automatic retries (such as a device-connect notification) so
    /// background checks don't flash "Connecting…" over an existing status view.
    public func connect(background: Bool = false) {
        guard session == nil else { return }
        guard connectTask == nil else {
            followUpWanted = true
            return
        }
        if !background || connection == .idle {
            connection = .connecting
        }
        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let epoch = self.batteryEpoch
                let opened = try await self.opener()
                self.adopt(opened, freshBattery: epoch == self.batteryEpoch)
            } catch HeadsetError.notSupported(let model) {
                self.bluetoothDenied = false
                self.connection = .notSupported(model)
            } catch {
                self.bluetoothDenied = (error as? HeadsetError) == .bluetoothDenied
                self.connection = .unavailable(Self.describe(error))
            }
            self.connectTask = nil
            if self.followUpWanted {
                self.followUpWanted = false
                if self.session == nil { self.connect(background: true) }
            }
        }
    }

    /// Periodic background retry. Skips states where polling can't help: an unsupported headset stays
    /// unsupported until another device connects, and denied Bluetooth permission needs System Settings.
    public func retryInBackground() {
        guard !isNotSupported, !bluetoothDenied else { return }
        connect(background: true)
    }

    /// Re-reads battery and codec if connected (throttled within `minRefreshInterval`), otherwise tries to connect.
    public func refresh(force: Bool = false) {
        guard let session else { return connect(background: true) }
        let now = ContinuousClock.now
        if !force, let lastRefreshed, now - lastRefreshed < Self.minRefreshInterval { return }
        lastRefreshed = now
        coordinator.refresh(.live) { [weak session] in try? await session?.refreshLive() }
    }

    public func refreshBattery() {
        guard let session, profile == .wh1000xm6 else { return }
        coordinator.refresh(.battery) { [weak session] in try? await session?.refreshBattery() }
    }

    /// Drop an unsent polling request on pause, opt-out or sleep. Panel reads remain independent.
    public func cancelBatteryRefresh() { coordinator.cancelBatteryRefresh() }

    public func invalidateBatteryReads() {
        batteryEpoch &+= 1
        coordinator.invalidateBatteryReads()
    }

    public func disconnect() {
        session?.close()
    }

    private func adopt(_ opened: any HeadsetControl, freshBattery: Bool) {
        generation += 1
        let owner = generation
        session = opened
        coordinator = opened.coordinator ?? HeadsetCoordinator()
        deviceAddress = opened.address.isEmpty ? nil : opened.address
        suppressTemporaryEcho = false
        deviceName = opened.deviceName
        profile = opened.profile
        lastFocusOnVoice = false
        applyState(opened.state)
        rememberFocus(state.noise)
        lastRefreshed = .now
        bluetoothDenied = false
        connection = .connected
        message = nil
        coordinator.onSample = { [weak self] sample in
            guard let self, generation == owner else { return }
            if let sample { onBatterySample?(sample) } else { onInvalidBatterySample?() }
        }
        coordinator.onNoise = { [weak self] report, notification in
            guard let self, generation == owner, report.mode == .ambient else { return }
            if action?.hold == true {
                // A different, valid Ambient notification reflects an independent choice.
                guard notification, let value = report.reproducible, value != HeadsetAction.temporary,
                      value != action?.restoringAmbient else { return }
                lastFocusOnVoice = value.focusOnVoice
            } else if !suppressTemporaryEcho || !report.voice || report.level != HeadsetAction.temporary.ambientLevel {
                lastFocusOnVoice = report.voice
            }
        }
        opened.onStateChange = { [weak self] newState in
            guard let self, generation == owner else { return }
            if session?.coordinator == nil || profile != .wh1000xm6 { rememberFocus(newState.noise) }
            applyState(keepingUnsent(newState))
        }
        opened.onClose = { [weak self] reason in
            guard let self, generation == owner else { return }
            closed(reason)
        }
        // The channel may already have closed before the handler was installed.
        guard generation == owner else { return }
        guard !opened.isClosed else { return closed(.disconnected) }
        onDeviceChange?(deviceAddress)
        guard generation == owner, profile == .wh1000xm6 else { return }
        if !freshBattery {
            refresh(force: true)
        } else if let sample = state.battery {
            onBatterySample?(sample)
        }
    }

    private func rememberFocus(_ noise: NoiseControl?) {
        if let noise, noise.mode == .ambient { lastFocusOnVoice = noise.focusOnVoice }
    }

    private func closed(_ reason: HeadsetError) {
        generation += 1
        controlRevision += 1
        coordinator.close()
        if let action {
            let error = ActionFailure.disconnected
            if action.hold {
                if action.changed {
                    quickListenNeedsRecovery = true
                    quickListenFailedGeneration = generation
                    quickListenFailedCoordinator = action.coordinator
                }
                holdFailure = error
            }
            action.resolve(.failure(error))
        }
        action = nil
        actionBusy = false
        quickListening = false
        deviceAddress = nil
        session = nil
        pending.removeAll()
        running.removeAll()
        applyState(HeadsetState())
        lastRefreshed = nil
        bluetoothDenied = reason == .bluetoothDenied
        connection = .unavailable(Self.describe(reason))
        onDeviceChange?(nil)
    }

    /// The headphones' state, except for controls with a change still being sent, which keep the
    /// value the user chose until their own write settles.
    private func keepingUnsent(_ real: HeadsetState) -> HeadsetState {
        var merged = real
        if running.contains(.noise) { merged.noise = state.noise }
        if running.contains(.equalizer) { merged.equalizer = state.equalizer }
        if running.contains(.dsee) { merged.dsee = state.dsee }
        return merged
    }

    // MARK: - Changes

    public func setNoise(_ target: NoiseControl, inheritsLevel: Bool = false) {
        guard !actionBusy, let session else { return }
        guard let admission = session.captureNoiseAdmission(target: target, inheritsLevel: inheritsLevel) else {
            message = Self.describe(HeadsetError.notConfirmed)
            return
        }
        if target.mode == .ambient { suppressTemporaryEcho = false }
        rememberFocus(target)
        var next = state
        next.noise = target
        applyState(next)
        submit(.noise) { try await $0.setNoise(target, inheritsLevel: inheritsLevel, admission: admission) }
    }

    /// Counts preset picks, including re-picking the current one, so pending curve edits can be dropped.
    public private(set) var presetSelections = 0

    public func selectPreset(_ code: UInt8) {
        guard !actionBusy, let session else { return }
        guard let admission = session.captureEQAdmission(for: code, manualCurve: nil) else {
            message = Self.describe(HeadsetError.refused(.malformedCommand(0x58)))
            return
        }
        presetSelections += 1
        if var eq = state.equalizer {
            eq.preset = code
            var next = state
            next.equalizer = eq
            applyState(next)
        }
        submit(.equalizer) { try await $0.selectPreset(code, admission: admission) }
    }

    /// A manual curve in dB, 31 Hz first.
    public func setCurve(_ decibels: [Int]) {
        guard !actionBusy, let session else { return }
        guard let admission = session.captureEQAdmission(for: Equalizer.manualPreset, manualCurve: decibels) else {
            message = Self.describe(HeadsetError.refused(.malformedCommand(0x58)))
            return
        }
        var next = state
        next.equalizer = EqualizerSetting(preset: Equalizer.manualPreset, bands: decibels)
        applyState(next)
        submit(.equalizer) { try await $0.setManualCurve(decibels, admission: admission) }
    }

    public func setDSEE(_ enabled: Bool) {
        guard !actionBusy, let session else { return }
        guard let admission = session.captureDSEEAdmission() else {
            message = Self.describe(HeadsetError.refused(.malformedCommand(0xE8)))
            return
        }
        var next = state
        next.dsee = enabled
        applyState(next)
        submit(.dsee) { try await $0.setDSEE(enabled, admission: admission) }
    }

    private func submit(_ control: Control, _ change: @escaping @MainActor (any HeadsetControl) async throws -> Void) {
        guard session != nil else { return }
        pending[control] = change
        guard !running.contains(control) else { return }
        running.insert(control)
        coordinator.beginManual()
        let owner = generation
        Task { await drain(control, generation: owner) }
    }

    private func drain(_ control: Control, generation owner: Int) async {
        while generation == owner, let session, let change = pending.removeValue(forKey: control) {
            do {
                try await change(session)
                if generation == owner { message = nil }
            } catch {
                if generation == owner {
                    message = Self.describe(error)
                    // Invalidate pending coalesced edits AND any coordinator action waiting for
                    // manual writes to settle on confirmation/integrity failure (A2-S2-04, A3-S2-05).
                    pending.removeAll()
                    let actionError: ActionFailure = switch error as? HeadsetError {
                    case .disconnected, .timedOut: .disconnected
                    default: .malformed
                    }
                    coordinator.failWaiting(with: actionError)
                }
            }
        }
        // The session changed underneath: its state was already reset, so leave everything alone.
        guard generation == owner else { return }
        running.remove(control)
        // Settle this control on what the headphones report; others still sending keep their values.
        if let session {
            applyState(keepingUnsent(session.state))
            if control == .noise { rememberFocus(session.state.noise) }
        }
        coordinator.endManual()
    }

    static func describe(_ error: any Error) -> String {
        guard let error = error as? HeadsetError else { return "\(error)" }
        switch error {
        case .noHeadphones: return "Headphones not connected"
        case .bluetoothDenied: return "Allow Bluetooth for Muffle in System Settings > Privacy & Security"
        case .lockUnavailable: return error.description
        case .busy: return "Muffle is already connected in another window or the CLI"
        case .openFailed(let code):
            // 0xE00002BC is what the headphones give while another app (or a missing Bluetooth
            // permission) blocks the control channel; the two look the same from here.
            if UInt32(bitPattern: code) == 0xE000_02BC {
                return "Can't reach the controls. Close Sound Connect on your phone, and check Muffle's Bluetooth permission"
            }
            return String(format: "Couldn't open the headphone controls (0x%08X)", UInt32(bitPattern: code))
        case .channelMissing: return "macOS didn't hand over the control channel"
        case .handshakeFailed: return "Headphones didn't answer"
        case .notSupported(let model): return "\(model) isn't supported yet"
        case .timedOut: return "Headphones stopped answering"
        case .disconnected: return "Disconnected"
        case .refused: return "Blocked by the safety check"
        case .notConfirmed: return "The headphones didn't apply that change"
        }
    }
}

extension HeadsetModel {
    private func claim(noise: NoiseControl?, preset: UInt8?, dsee: Bool?, hold: Bool, useStoredLevel: Bool = false) throws -> HeadsetAction {
        guard action == nil else { throw ActionFailure.busy }
        guard let session, !session.isClosed, let deviceAddress, profile == .wh1000xm6,
              session.coordinator === coordinator else { throw ActionFailure.unavailable }
        let owner = generation
        let operation = HeadsetAction(coordinator: coordinator, noise: noise, preset: preset, dsee: dsee,
                                      hold: hold, useStoredLevel: useStoredLevel) { [weak self, weak session] in
            guard let self, let session else { return false }
            return generation == owner && self.session === session && !session.isClosed
                && session.address == deviceAddress && session.profile == .wh1000xm6
        }
        action = operation
        actionBusy = true
        controlRevision += 1
        return operation
    }

    /// True when a newly verified WH-1000XM6 session distinct from the interrupted session is active
    /// and no hold is running, allowing explicit user acknowledgement to clear recovery (A9-S2-05).
    public var canAcknowledgeQuickListenRecovery: Bool {
        guard quickListenNeedsRecovery else { return true }
        guard isConnected,
              let session, !session.isClosed,
              profile == .wh1000xm6,
              action == nil, !quickListening,
              let failedGen = quickListenFailedGeneration,
              generation != failedGen else {
            return false
        }
        if let failedCoordinator = quickListenFailedCoordinator,
           session.coordinator === failedCoordinator {
            return false
        }
        return true
    }

    /// Deliberate recovery transition after an interrupted Quick Listen hold (A9-S2-05).
    /// Succeeds ONLY after explicit acknowledgement on a newly verified WH-1000XM6 session; never
    /// clears the failed session's `disableRestoration()` prohibition.
    @discardableResult
    public func acknowledgeQuickListenRecovery() -> Bool {
        guard quickListenNeedsRecovery else { return true }
        guard canAcknowledgeQuickListenRecovery else { return false }
        quickListenNeedsRecovery = false
        quickListenFailedGeneration = nil
        quickListenFailedCoordinator = nil
        holdFailure = nil
        return true
    }

    private func finish(_ operation: HeadsetAction, failure: ActionFailure? = nil) {
        guard action === operation else { return }
        if operation.hold {
            quickListening = false
            if operation.changed && failure != nil {
                quickListenNeedsRecovery = true
                quickListenFailedGeneration = generation
                quickListenFailedCoordinator = operation.coordinator
            }
            holdFailure = operation.changed ? failure : nil
            if operation.changed { suppressTemporaryEcho = true }
        }
        operation.coordinator.release(operation)
        action = nil
        actionBusy = false
        if let failure { operation.resolve(.failure(failure)) }
        else { operation.resolve(.success(())) }
    }

    public func applyScene(noise: NoiseControl?, preset: UInt8?, dsee: Bool?, useStoredLevel: Bool = false) async throws {
        let operation = try claim(noise: noise, preset: preset, dsee: dsee, hold: false, useStoredLevel: useStoredLevel)
        do {
            try await operation.start()
            try coordinator.check(operation)
            if let session { applyState(session.state) }
            if noise?.mode == .ambient { rememberFocus(state.noise) }
            finish(operation)
        } catch {
            let failure = await operation.describeFailure(error)
            finish(operation, failure: failure)
            throw failure
        }
    }

    public func beginQuickListen() async throws {
        guard !quickListenNeedsRecovery else { throw ActionFailure.restore }
        let operation = try claim(noise: HeadsetAction.temporary, preset: nil, dsee: nil, hold: true)
        holdFailure = nil
        do {
            try await operation.start()
            try coordinator.check(operation)
            quickListening = true
            if operation.releaseRequested || Task.isCancelled {
                try await endQuickListen()
            }
        } catch {
            if action !== operation { throw error }
            if error is CancellationError, !operation.changed {
                finish(operation)
                return
            }
            let failure = await operation.describeFailure(error)
            finish(operation, failure: failure)
            throw failure
        }
    }

    public func endQuickListen() async throws {
        guard let operation = action, operation.hold else {
            if let holdFailure { throw holdFailure }
            return
        }
        operation.releaseRequested = true
        guard operation.ready, !operation.ending else { return try await operation.waitForRelease() }
        do {
            try await operation.restore()
            try coordinator.check(operation)
            finish(operation)
        } catch {
            let failure = await operation.describeFailure(error)
            if operation.changed { operation.coordinator.disableRestoration() }
            finish(operation, failure: failure)
            throw failure
        }
    }
}
