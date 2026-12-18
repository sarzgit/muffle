import MuffleWire

extension HeadsetCoordinator {
    /// In-memory transport for the offline panel and tests. It has no channel or hardware setter.
    package static func simulated(
        state: @escaping () -> HeadsetState, publish: @escaping (HeadsetState) -> Void
    ) -> HeadsetCoordinator {
        let coordinator = HeadsetCoordinator()
        coordinator.supportsRestore = { _ in true }
        coordinator.send = { [weak coordinator] request, complete in
            guard let coordinator else { return complete(.failure(HeadsetError.disconnected)) }
            var sample = state()
            var body: [UInt8]
            switch request.body[0] {
            case 0x66:
                guard let noise = sample.noise else { return complete(.failure(HeadsetError.notConfirmed)) }
                body = [0x67] + noise.command.dropFirst()
                body[5] = noise.focusOnVoice ? 1 : 0
            case 0x68:
                body = [0x69] + request.body.dropFirst()
                if body[4] == 0, let prior = sample.noise {
                    body[5] = prior.focusOnVoice ? 1 : 0
                    body[6] = UInt8(prior.ambientLevel)
                }
            case 0x50:
                guard let capability = sample.equalizerCapability, let count = UInt8(exactly: capability.presets.count)
                else { return complete(.failure(HeadsetError.notConfirmed)) }
                body = [0x51, 4, 10, 13, count] + capability.presets.flatMap { [$0.code, UInt8(0)] }
            case 0x56, 0x58:
                guard let eq = sample.equalizer else { return complete(.failure(HeadsetError.notConfirmed)) }
                let code = request.reply == nil ? request.body[2] : eq.preset
                let header: [UInt8] = [request.reply == nil ? 0x59 : 0x57, 0, code, 10]
                body = header + eq.bands.map { UInt8(clamping: $0 + 6) }
            case 0xE6:
                guard let enabled = sample.dsee else { return complete(.failure(HeadsetError.notConfirmed)) }
                body = [0xE7, 1, enabled ? 1 : 0]
            case 0xE8:
                body = [0xE9, 1, request.body[2]]
            default: return complete(.failure(HeadsetError.notConfirmed))
            }
            let packet = Packet(dataType: Packet.Kind.command.rawValue, sequence: 0, body: body)
            coordinator.observe(packet, expected: request.reply != nil)
            coordinator.received(packet)
            if sample.apply(packet, profile: .wh1000xm6) { publish(sample) }
            complete(.success(request.reply == nil ? nil : packet))
        }
        return coordinator
    }
}
