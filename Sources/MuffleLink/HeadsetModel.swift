import Foundation
import MuffleWire
import Observation

/// What the model needs from an open session. `HeadsetSession` is the real one; tests use a fake.
@MainActor
public protocol HeadsetControl: AnyObject {
    var state: HeadsetState { get }
    var deviceName: String { get }
    var profile: DeviceProfile { get }
    var onStateChange: ((HeadsetState) -> Void)? { get set }
    var onClose: ((HeadsetError) -> Void)? { get set }
    /// True once closed. Checked after installing `onClose`, in case the close came first.
    var isClosed: Bool { get }
    func refreshLive() async throws
    func setNoise(_ target: NoiseControl) async throws
    func selectPreset(_ code: UInt8) async throws
    func setManualCurve(_ decibels: [Int]) async throws
    func setDSEE(_ enabled: Bool) async throws
    func close()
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
    public private(set) var state = HeadsetState() {
        didSet {
            if let noise = state.noise, noise.mode == .ambient { lastFocusOnVoice = noise.focusOnVoice }
        }
    }
    /// Focus on Voice as last seen in Ambient Sound. The headphones clear it in other modes, so
    /// switching back to Ambient restores it from here.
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
                let opened = try await self.opener()
                self.adopt(opened)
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
        Task { try? await session.refreshLive() }
    }

    public func disconnect() {
        session?.close()
    }

    private func adopt(_ opened: any HeadsetControl) {
        generation += 1
        session = opened
        deviceName = opened.deviceName
        profile = opened.profile
        lastFocusOnVoice = false  // set again below if these headphones are in Ambient
        state = opened.state
        lastRefreshed = .now
        bluetoothDenied = false
        connection = .connected
        message = nil
        opened.onStateChange = { [weak self] newState in
            guard let self else { return }
            self.state = self.keepingUnsent(newState)
        }
        opened.onClose = { [weak self] reason in self?.closed(reason) }
        // The session may have closed before the callback was installed.
        if opened.isClosed { closed(.disconnected) }
    }

    private func closed(_ reason: HeadsetError) {
        generation += 1
        session = nil
        pending.removeAll()
        running.removeAll()
        state = HeadsetState()
        lastRefreshed = nil
        bluetoothDenied = reason == .bluetoothDenied
        connection = .unavailable(Self.describe(reason))
    }

    /// The headphones' state, except for controls with a change still being sent, which keep the
    /// value the user chose until their own write settles.
    private func keepingUnsent(_ real: HeadsetState) -> HeadsetState {
        let busy = running.union(pending.keys)
        var merged = real
        if busy.contains(.noise) { merged.noise = state.noise }
        if busy.contains(.equalizer) { merged.equalizer = state.equalizer }
        if busy.contains(.dsee) { merged.dsee = state.dsee }
        return merged
    }

    // MARK: - Changes

    public func setNoise(_ target: NoiseControl) {
        state.noise = target
        submit(.noise) { try await $0.setNoise(target) }
    }

    /// Counts preset picks, including re-picking the current one, so pending curve edits can be dropped.
    public private(set) var presetSelections = 0

    public func selectPreset(_ code: UInt8) {
        presetSelections += 1
        if var eq = state.equalizer {
            eq.preset = code
            state.equalizer = eq
        }
        submit(.equalizer) { try await $0.selectPreset(code) }
    }

    /// A manual curve in dB, 31 Hz first.
    public func setCurve(_ decibels: [Int]) {
        state.equalizer = EqualizerSetting(preset: Equalizer.manualPreset, bands: decibels)
        submit(.equalizer) { try await $0.setManualCurve(decibels) }
    }

    public func setDSEE(_ enabled: Bool) {
        state.dsee = enabled
        submit(.dsee) { try await $0.setDSEE(enabled) }
    }

    private func submit(_ control: Control, _ change: @escaping @MainActor (any HeadsetControl) async throws -> Void) {
        guard session != nil else { return }
        pending[control] = change
        guard !running.contains(control) else { return }
        running.insert(control)
        let owner = generation
        Task { await drain(control, generation: owner) }
    }

    private func drain(_ control: Control, generation owner: Int) async {
        while generation == owner, let session, let change = pending.removeValue(forKey: control) {
            do {
                try await change(session)
                if generation == owner { message = nil }
            } catch {
                if generation == owner { message = Self.describe(error) }
            }
        }
        // The session changed underneath: its state was already reset, so leave everything alone.
        guard generation == owner else { return }
        running.remove(control)
        // Settle this control on what the headphones report; others still sending keep their values.
        if let session { state = keepingUnsent(session.state) }
    }

    static func describe(_ error: any Error) -> String {
        guard let error = error as? HeadsetError else { return "\(error)" }
        switch error {
        case .noHeadphones: return "Headphones not connected"
        case .bluetoothDenied: return "Allow Bluetooth for Muffle in System Settings > Privacy & Security"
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
