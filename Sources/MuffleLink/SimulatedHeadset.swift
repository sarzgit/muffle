import BloodBridge
import BloodMuffle
import MuffleWire

extension HeadsetCoordinator {
    /// Thin in-memory transport shim backed by Blood `muffle_session_simulate_xm6_reply` (A3-S2-11).
    /// Has no Bluetooth channel or hardware setter.
    package static func simulated(
        state: @escaping () -> HeadsetState, publish: @escaping (HeadsetState) -> Void
    ) -> HeadsetCoordinator {
        let coordinator = HeadsetCoordinator()
        coordinator.supportsRestore = { _ in true }
        coordinator.send = { [weak coordinator] request, complete in
            guard let coordinator else { return complete(.failure(HeadsetError.disconnected)) }
            var sample = state()
            guard let body = simulateXM6Reply(for: request, state: sample) else {
                return complete(.failure(HeadsetError.notConfirmed))
            }
            let packet = Packet(dataType: Packet.Kind.command.rawValue, sequence: 0, body: body)
            coordinator.observe(packet, expected: request.reply != nil)
            coordinator.received(packet)
            if sample.apply(packet, profile: .wh1000xm6) { publish(sample) }
            complete(.success(request.reply == nil ? nil : packet))
        }
        return coordinator
    }

    private static func simulateXM6Reply(for request: Request, state: HeadsetState) -> [UInt8]? {
        let isSetter: UInt8 = request.reply == nil ? 1 : 0
        let hasNoise: UInt8 = state.noise != nil ? 1 : 0
        let noiseMode: UInt8 = switch state.noise?.mode {
        case .off: 0
        case .noiseCancelling: 1
        case .ambient: 2
        case nil: 0
        }
        let noiseVoice: UInt8 = state.noise?.focusOnVoice == true ? 1 : 0
        let noiseLevel = UInt8(clamping: state.noise?.ambientLevel ?? 1)
        let capPresets: [UInt8] = state.equalizerCapability?.presets.map(\.code) ?? []
        let hasCap: UInt8 = state.equalizerCapability != nil ? 1 : 0
        let eqBands: [Int32] = state.equalizer?.bands.map { Int32(clamping: $0) } ?? []
        let hasEq: UInt8 = state.equalizer != nil ? 1 : 0
        let eqPreset: UInt8 = state.equalizer?.preset ?? 0
        let hasDsee: UInt8 = state.dsee != nil ? 1 : 0
        let dseeEnabled: UInt8 = state.dsee == true ? 1 : 0

        func run(cap: Int) -> (muffle_core_wire_WireResult, [UInt8])? {
            var out = [UInt8](repeating: 0, count: max(1, cap))
            guard let res = try? BloodRuntime.call({
                BloodRuntime.withNonNullInput(request.body) { reqPtr, reqLen in
                    BloodRuntime.withNonNullInput(capPresets) { capPtr, capLen in
                        BloodRuntime.withNonNullInt32Input(eqBands) { eqPtr, eqLen in
                            BloodRuntime.withNonNullOutput(&out) { outPtr, outLen in
                                muffle_session_simulate_xm6_reply(
                                    reqPtr, reqLen, isSetter,
                                    hasNoise, noiseMode, noiseVoice, noiseLevel,
                                    hasCap, capPtr, capLen,
                                    hasEq, eqPreset, eqPtr, eqLen,
                                    hasDsee, dseeEnabled,
                                    outPtr, outLen
                                )
                            }
                        }
                    }
                }
            }) else { return nil }
            return (res, out)
        }

        guard let (first, firstBuf) = run(cap: 64) else { return nil }
        if first.status == 0, first.written <= UInt64(firstBuf.count) {
            return Array(firstBuf.prefix(Int(first.written)))
        }
        if first.status == 8, first.required > 0, first.required <= 4096,
           let (second, secondBuf) = run(cap: Int(first.required)),
           second.status == 0, second.written <= UInt64(secondBuf.count) {
            return Array(secondBuf.prefix(Int(second.written)))
        }
        return nil
    }
}
