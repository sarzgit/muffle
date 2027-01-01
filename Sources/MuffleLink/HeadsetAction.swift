import Foundation
import MuffleWire

struct ActionFailure: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }

    static let busy = Self(reason: "A headphone action is in progress. Try again when it finishes.")
    static let unavailable = Self(reason: "Connect a verified WH-1000XM6 to use this control.")
    static let disconnected = Self(reason: "Connection changed. Reconnect and check the current settings.")
    static let malformed = Self(reason: "Couldn't verify headphone settings. Refresh or reconnect.")
    static let conflict = Self(reason: "Headphone settings changed during the action. Check them before retrying.")
    static let adaptive = Self(reason: "In Sound Connect, turn off Auto Ambient Sound and choose Standard sensitivity. Then close it and reconnect.")
    static let level = Self(reason: "Choose an explicit Ambient level from 1 to 20 first.")
    static let restore = Self(reason: "Quick Listen requires a verified XM6 connection on firmware 3.1.5. Check the noise setting and reconnect.")
    static let preset = Self(reason: "Choose a preset supported by these headphones.")
}

private enum Field: String {
    case noise = "Noise control", capability = "EQ presets", eq = "Equalizer", dsee = "DSEE"

    var query: Request {
        switch self {
        case .noise: .read(NoiseControl.query)
        case .capability: .read(Equalizer.describeQuery, matchSubType: false)
        case .eq: .read(Equalizer.query)
        case .dsee: .read(DSEE.query)
        }
    }

    init?(opcode: UInt8) {
        switch opcode {
        case 0x67, 0x69: self = .noise
        case 0x51: self = .capability
        case 0x57, 0x59: self = .eq
        case 0xE7, 0xE9: self = .dsee
        default: return nil
        }
    }

    func decode(_ body: [UInt8]) throws -> Reading {
        switch self {
        case .noise:
            guard let value = XM6Noise(body: body) else { throw ActionFailure.malformed }
            return .noise(value)
        case .capability:
            guard let value = EqualizerCapability.verifiedLive(body: body, profile: .wh1000xm6)
            else { throw ActionFailure.malformed }
            return .capability(value)
        case .eq:
            guard let value = EqualizerSetting(body: body), value.bands.count == 10, body.count == 14,
                  DeviceProfile.wh1000xm6.presets.contains(value.preset) else { throw ActionFailure.malformed }
            return .eq(value)
        case .dsee:
            guard body.count == 3, let value = DSEE.isEnabled(body: body) else { throw ActionFailure.malformed }
            return .dsee(value)
        }
    }
}

private enum Reading: Equatable {
    case noise(XM6Noise), capability(EqualizerCapability), eq(EqualizerSetting), dsee(Bool)
}

/// Object identity is the operation ID. Only this instance can use its reservation.
@MainActor
final class HeadsetAction {
    let coordinator: HeadsetCoordinator
    let isCurrent: () -> Bool
    let hold: Bool
    private let fields: [Field]
    private var noise: NoiseControl?
    private let useStoredLevel: Bool
    private let preset: UInt8?
    private let dsee: Bool?
    private var original: XM6Noise?
    private(set) var restoringAmbient: NoiseControl?
    private var latestNoise: XM6Noise?
    private var waitingForNoiseEvent = false
    private var noiseWaiter: CheckedContinuation<Void, Never>?
    private var expected: [Field: Reading] = [:]
    private var selectingPreset: UInt8?
    private var reading: Field?
    private var reply: Packet?
    private(set) var failure: ActionFailure?
    private(set) var reporting = false
    private var uncertain = Set<Field>()
    private(set) var changed = false
    private(set) var ready = false
    var releaseRequested = false
    var ending = false
    private var releases: [CheckedContinuation<Void, Error>] = []
    /// Injectable noise command builder for fault-injection testing of encoder failures (A2-S2-08, N2-S2-02).
    package var noiseCommandBuilder: (NoiseControl) throws -> [UInt8] = {
        try $0.checkedCommand(subType: NoiseControl.subType)
    }

    static let temporary = NoiseControl(mode: .ambient, focusOnVoice: true, ambientLevel: 20)

    init(coordinator: HeadsetCoordinator, noise: NoiseControl?, preset: UInt8?, dsee: Bool?,
         hold: Bool, useStoredLevel: Bool = false, isCurrent: @escaping () -> Bool) {
        self.coordinator = coordinator
        self.noise = noise
        self.preset = preset
        self.dsee = dsee
        self.hold = hold
        self.useStoredLevel = useStoredLevel
        self.isCurrent = isCurrent
        fields = (noise == nil ? [] : [.noise]) + (preset == nil ? [] : [.capability, .eq])
            + (dsee == nil ? [] : [.dsee])
    }

    func waitForRelease() async throws {
        try await withCheckedThrowingContinuation { releases.append($0) }
    }

    func resolve(_ result: Result<Void, Error>) {
        resumeNoiseWaiter()
        for waiter in releases { waiter.resume(with: result) }
        releases.removeAll()
    }

    private func resumeNoiseWaiter() {
        let waiter = noiseWaiter
        noiseWaiter = nil
        waiter?.resume()
    }

    /// The XM6 can send a full read response before its corresponding notification.
    /// Do not issue another noise write while that earlier event is still outstanding.
    private func settleNoiseEvent() async throws {
        guard waitingForNoiseEvent else { return }
        try coordinator.check(self)
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            self?.resumeNoiseWaiter()
        }
        await withCheckedContinuation { noiseWaiter = $0 }
        deadline.cancel()
        try coordinator.check(self)
        guard !waitingForNoiseEvent else { throw ActionFailure.malformed }
        // A delayed event may arrive well after the first reply. Check ownership
        // against another fresh read immediately before advancing.
        try await read(.noise)
    }

    func invalidate(_ error: ActionFailure) {
        resumeNoiseWaiter()
        if error == .malformed { latestNoise = nil }
        if reporting { uncertain.formUnion(fields) }
        if failure == nil { failure = error }
    }

    private func reject(_ field: Field, _ error: ActionFailure) {
        if reporting { uncertain.insert(field) }
        else { invalidate(error) }
    }

    /// Called before the state diff, even for unchanged values, and before the awaiting task runs.
    /// A later matching value can never undo an earlier conflict.
    func observe(_ packet: Packet, expected isReply: Bool) {
        guard packet.kind == .command else { return }
        guard let opcode = packet.opcode else { return invalidate(.malformed) }
        guard let field = Field(opcode: opcode), fields.contains(field) else { return }
        let response = opcode == field.query.reply?.opcode
        guard !response || (isReply && reading == field && reply == nil) else {
            return reject(field, .malformed)
        }
        if response { reply = packet }
        guard let value = try? field.decode(packet.body) else { return reject(field, .malformed) }
        if case .noise(let noise) = value { latestNoise = noise }
        if field == .eq, let selectingPreset, case .eq(let setting) = value {
            guard setting.preset == selectingPreset else { return reject(field, .conflict) }
            self.selectingPreset = nil
        } else if let previous = expected[field], previous != value {
            return reject(field, .conflict)
        }
        expected[field] = value
        if opcode == 0x69 && waitingForNoiseEvent {
            waitingForNoiseEvent = false
            resumeNoiseWaiter()
        }
    }

    /// Called within the synchronous enqueue boundary, after the session and queue checks.
    func prepare(_ request: Request) throws {
        if reporting {
            guard request.reply != nil else { throw ActionFailure.conflict }
            return
        }
        if !hold || (!changed && !ending) {
            try Task.checkCancellation()
            if hold && releaseRequested { throw CancellationError() }
        }
        if request.reply == nil {
            changed = true
            if request.body.first == 0x68 {
                latestNoise = nil
                var body = request.body
                body[0] = 0x67
                // Cancel and Off only change the mode. Their setter must still send
                // a zero voice byte, while the headset reports its retained value.
                if body[4] == 0, case .noise(let prior) = expected[.noise] {
                    body[5] = prior.voice ? 1 : 0
                }
                expected[.noise] = try Field.noise.decode(body)
                waitingForNoiseEvent = hold && body[4] == 1
            } else if request.body.first == 0x58 {
                selectingPreset = request.body[2]
                expected[.eq] = nil
            } else {
                expected[.dsee] = .dsee(request.body[2] == 1)
            }
        }
    }

    @discardableResult
    private func read(_ field: Field) async throws -> Reading {
        reading = field
        reply = nil
        defer { reading = nil }
        let packet = try await coordinator.perform(field.query, for: self)
        try coordinator.check(self)
        guard let packet, packet == reply, let value = expected[field],
              try field.decode(packet.body) == value else { throw ActionFailure.malformed }
        return value
    }

    private func encodeNoise(_ noise: NoiseControl) throws -> [UInt8] {
        do {
            return try noiseCommandBuilder(noise)
        } catch {
            throw ActionFailure.malformed
        }
    }

    private func write(_ body: [UInt8], intent: WriteIntent, confirm field: Field) async throws {
        // Fail closed before Request.write precondition if an encoder produced empty or non-setter bytes (A2-S2-08, N2-S2-02).
        guard let op = body.first, OpcodeGate.setters.contains(op) else {
            throw ActionFailure.malformed
        }
        let auth = WriteAuthorization(profile: .wh1000xm6, intent: intent)
        _ = try await coordinator.perform(.write(body), writeAuth: auth, for: self)
        try coordinator.check(self)
        try await read(field)
    }

    func start() async throws {
        guard !fields.isEmpty else { throw ActionFailure(reason: "Choose at least one headphone setting.") }
        try await coordinator.acquire(self)
        for field in fields { try await read(field) }
        if hold && releaseRequested { throw CancellationError() }
        try Task.checkCancellation()

        if let preset {
            guard case .capability(let capability) = expected[.capability],
                  DeviceProfile.wh1000xm6.presets.contains(preset),
                  capability.presets.contains(where: { $0.code == preset }) else { throw ActionFailure.preset }
        }
        if var target = noise, case .noise(let report) = expected[.noise] {
            if target.mode != .ambient { target.focusOnVoice = false }
            if useStoredLevel || target.mode != .ambient {
                // Mode shortcuts never supply a level. Read the unmodified byte,
                // including an unrepresentable zero, before constructing the write.
                target.ambientLevel = report.level
            }
            if useStoredLevel && report.mode == .ambient && target.mode == .ambient {
                target.focusOnVoice = report.voice
            }
            guard NoiseControl.levels.contains(target.ambientLevel) else { throw ActionFailure.level }
            noise = target
            if report.autoAmbient != 0 || report.sensitivity != 0 { throw ActionFailure.adaptive }
            if hold && coordinator.restoreDisabled { throw ActionFailure.restore }
            if report.reproducible != target {
                if hold {
                    guard report.reproducible != nil else { throw ActionFailure.level }
                    guard coordinator.supportsRestore(report) else { throw ActionFailure.restore }
                    original = report
                }
                try await write(
                    try encodeNoise(target),
                    intent: .noise(mode: target.mode, focusOnVoice: target.focusOnVoice, ambientLevel: target.ambientLevel),
                    confirm: .noise
                )
            }
        }
        if let preset, case .eq(let value) = expected[.eq], value.preset != preset {
            try await write(Equalizer.selectPreset(preset), intent: .eqPreset(code: preset, ultMode: nil), confirm: .eq)
        }
        if let dsee, expected[.dsee] != .dsee(dsee) {
            try await write(DSEE.command(enabled: dsee), intent: .dsee(enabled: dsee), confirm: .dsee)
        }
        // A single confirmation already covers a one-field action. Check the whole combination
        // after multiple fields, including any that were unchanged before the first write.
        let settings = fields.filter { $0 != .capability }
        if changed && settings.count > 1 {
            for field in settings { try await read(field) }
        }
        try coordinator.check(self)
        if !hold { try Task.checkCancellation() }
        ready = true
    }

    func restore() async throws {
        ending = true
        try coordinator.check(self)
        try await read(.noise)
        if let original {
            try await settleNoiseEvent()
            guard let steps = coordinator.verifiedRestoreSteps(for: original) else {
                throw ActionFailure.restore
            }
            // The XM6 ignores level and voice on non-Ambient writes. Restore those
            // fields while still in Ambient, and require a fresh match before the
            // final mode change. Each legitimate step mints its own single-use WriteAuthorization.
            if let ambient = steps.ambientStep {
                restoringAmbient = ambient
                try await write(
                    try encodeNoise(ambient),
                    intent: .noise(mode: .ambient, focusOnVoice: ambient.focusOnVoice, ambientLevel: ambient.ambientLevel),
                    confirm: .noise
                )
            }
            if let target = steps.finalStep {
                try await settleNoiseEvent()
                guard coordinator.verifiedRestoreSteps(for: original) != nil else { throw ActionFailure.restore }
                try await write(
                    try encodeNoise(target),
                    intent: .noise(mode: target.mode, focusOnVoice: false, ambientLevel: target.ambientLevel),
                    confirm: .noise
                )
            }
            guard expected[.noise] == .noise(original) else { throw ActionFailure.conflict }
        }
        try coordinator.check(self)
    }

    private func matches(_ value: Reading) -> Bool {
        switch value {
        case .noise(let actual): actual.reproducible == noise
        case .eq(let actual): actual.preset == preset
        case .dsee(let actual): actual == dsee
        case .capability: false
        }
    }

    /// Refresh for reporting only. Never roll back, retry a setter or revive ownership.
    func describeFailure(_ error: Error) async -> ActionFailure {
        let reason = failure?.reason ?? (error as? ActionFailure)?.reason
            ?? (error is CancellationError ? "Action cancelled." : HeadsetModel.describe(error))
        guard changed else { return ActionFailure(reason: reason) }
        if hold {
            let detail: String
            if isCurrent(), let latestNoise {
                switch latestNoise.mode {
                case .off: detail = "Last reported mode was Off."
                case .noiseCancelling: detail = "Last reported mode was Noise Cancelling."
                case .ambient: detail = "Last reported Ambient level was \(latestNoise.level)."
                }
            } else {
                detail = "Ambient may still be on."
            }
            return ActionFailure(reason: reason + " " + detail + " Check noise control manually.")
        }
        reporting = true
        let settings = fields.filter { $0 != .capability }
        var refreshed: [Field: Reading] = [:]
        selectingPreset = nil
        for field in settings {
            expected[field] = nil
            refreshed[field] = try? await read(field)
        }
        if !isCurrent() { uncertain.formUnion(settings) }
        let status = settings.map { field in
            let result = uncertain.contains(field) ? nil : refreshed[field]
            let text = result.map { matches($0) ? "confirmed" : "doesn't match" } ?? "unknown"
            return "\(field.rawValue) \(text)"
        }
        return ActionFailure(reason: reason + " " + status.joined(separator: ", ") + ".")
    }
}
