import BloodBridge
import BloodMuffle
import Foundation
import MuffleWire

/// Verified CLI command action produced only when Blood `muffle_cli_parse` AND an independent
/// pure-Swift verification of raw `args` agree field-for-field.
public enum CLIAction: Equatable, Sendable {
    case help
    case status
    case probe
    case noise(NoiseMode, level: Int?, voice: Bool)
    case preset(String)
    case bands([Int])
    case dsee(Bool)

    public var isReadOnly: Bool {
        switch self {
        case .help, .status, .probe: true
        case .noise, .preset, .bands, .dsee: false
        }
    }
}

/// CLI outcome categories classified into POSIX exit codes in Blood `muffle_cli_exit_code` (A8-S2-08).
public enum CLIOutcome: Equatable, Sendable {
    case ok
    case help
    case runtimeError
    case refused
    case usageError
}

/// Independent pure-Swift verification boundary for CLI write authority plus Blood-backed
/// CLI status/hex formatters (A-S2-05, A3-S2-11, A8-S2-08).
public enum CLICommandGuard {
    public typealias BloodParser = ([UInt8]) throws -> muffle_core_cli_CliCommand
    public typealias BloodExitClassifier = (UInt8) throws -> Int32

    public static func bloodExitCode(_ outcomeCode: UInt8) throws -> Int32 {
        try BloodRuntime.call {
            muffle_cli_exit_code(outcomeCode)
        }
    }

    /// Classifies a CLI outcome into its exit code via Blood `muffle_cli_exit_code`, cross-checked
    /// independently in Swift (failing closed to non-zero `1` on any trap or mismatch) (A8-S2-08).
    public static func exitCode(
        for outcome: CLIOutcome,
        bloodClassifier: BloodExitClassifier = CLICommandGuard.bloodExitCode
    ) -> Int32 {
        let (code, expected): (UInt8, Int32) = switch outcome {
        case .ok: (0, 0)
        case .help: (1, 0)
        case .runtimeError: (2, 1)
        case .refused: (3, 1)
        case .usageError: (4, 2)
        }
        guard let bloodCode = try? bloodClassifier(code), bloodCode == expected else {
            return expected == 0 ? 1 : expected
        }
        return bloodCode
    }

    public static func bloodParse(_ nulJoined: [UInt8]) throws -> muffle_core_cli_CliCommand {
        try BloodRuntime.call {
            BloodRuntime.withNonNullInput(nulJoined) { ptr, len in
                muffle_cli_parse(ptr, len)
            }
        }
    }

    /// Parses `args` via Blood AND independently verifies exact field-for-field agreement in pure
    /// Swift. Any discrepancy, unknown enum code, or `is_read_only` mismatch fails closed (`nil`).
    public static func parseAndVerify(
        _ args: [String],
        bloodParser: BloodParser = CLICommandGuard.bloodParse
    ) -> CLIAction? {
        guard !args.isEmpty else { return nil }
        guard let swiftExpected = independentParse(args) else { return nil }

        var nulJoined: [UInt8] = []
        for a in args {
            nulJoined.append(contentsOf: a.utf8)
            nulJoined.append(0)
        }
        guard let parsed = try? bloodParser(nulJoined) else { return nil }

        let expectedReadOnly: UInt8 = swiftExpected.isReadOnly ? 1 : 0
        guard parsed.is_read_only == expectedReadOnly else { return nil }

        switch swiftExpected {
        case .help:
            guard parsed.kind == 1 else { return nil }
            return .help
        case .status:
            guard parsed.kind == 2 else { return nil }
            return .status
        case .probe:
            guard parsed.kind == 3 else { return nil }
            return .probe
        case .noise(let mode, let level, let voice):
            guard parsed.kind == 4 else { return nil }
            let expectedMode: UInt8 = switch mode {
            case .off: 0
            case .noiseCancelling: 1
            case .ambient: 2
            }
            guard parsed.noise_mode == expectedMode else { return nil }
            let expectedHasLevel: UInt8 = level != nil ? 1 : 0
            guard parsed.has_level == expectedHasLevel else { return nil }
            if let level {
                guard Int(parsed.level) == level else { return nil }
            }
            guard parsed.focus_on_voice == (voice ? 1 : 0) else { return nil }
            return swiftExpected
        case .preset:
            guard parsed.kind == 5 else { return nil }
            return swiftExpected
        case .bands(let values):
            guard parsed.kind == 6, Int(parsed.band_count) == values.count else { return nil }
            let all = [parsed.b0, parsed.b1, parsed.b2, parsed.b3, parsed.b4,
                       parsed.b5, parsed.b6, parsed.b7, parsed.b8, parsed.b9]
            let bloodBands = all.prefix(values.count).map(Int.init)
            guard bloodBands == values else { return nil }
            return swiftExpected
        case .dsee(let enabled):
            guard parsed.kind == 7, parsed.dsee_enabled == (enabled ? 1 : 0) else { return nil }
            return swiftExpected
        }
    }

    /// Verified model-specific execution target planned by Blood `muffle_cli_plan_execution`
    /// and cross-checked independently in Swift so a corrupted planner cannot alter write intent (A4-S2-09).
    public enum PlannedExecution: Equatable, Sendable {
        case statusOnly
        case probe
        case setNoise(NoiseControl)
        case setPreset(UInt8)
        case setBands([Int])
        case setDSEE(Bool)
        case refused(WireError)
        case error(String)
    }

    public typealias BloodPresetResolver = ([UInt8], [UInt8], [UInt8]) throws -> Int32
    public typealias BloodExecutionPlanner = (muffle_core_cli_CliCommand, muffle_core_wire_ProfileSpec, UInt8, UInt8, Int32) throws -> muffle_core_cli_CliExecutionPlan

    /// Guaranteed pairwise-disjoint backing buffer copy for multi-slice Blood C-ABI calls (A6-S2-07).
    private static func distinctCopy(_ bytes: [UInt8]) -> [UInt8] {
        var copy: [UInt8] = []
        copy.reserveCapacity(bytes.count)
        copy.append(contentsOf: bytes)
        return copy
    }

    public static func bloodResolvePreset(_ query: [UInt8], _ codes: [UInt8], _ namesNul: [UInt8]) throws -> Int32 {
        // Guarantee pairwise-disjoint storage even if a caller passes the same CoW Swift array (A6-S2-07).
        let qOwned = distinctCopy(query)
        let cOwned = distinctCopy(codes)
        let nOwned = distinctCopy(namesNul)
        return try BloodRuntime.call {
            BloodRuntime.withNonNullInput(qOwned) { qPtr, qLen in
                BloodRuntime.withNonNullInput(cOwned) { cPtr, cLen in
                    BloodRuntime.withNonNullInput(nOwned) { nPtr, nLen in
                        precondition(
                            UnsafeRawPointer(qPtr) != UnsafeRawPointer(cPtr)
                                && UnsafeRawPointer(qPtr) != UnsafeRawPointer(nPtr)
                                && UnsafeRawPointer(cPtr) != UnsafeRawPointer(nPtr)
                        )
                        return muffle_cli_resolve_preset(qPtr, qLen, cPtr, cLen, nPtr, nLen)
                    }
                }
            }
        }
    }

    public static func bloodPlanExecution(
        _ cmd: muffle_core_cli_CliCommand,
        _ spec: muffle_core_wire_ProfileSpec,
        _ hasNoise: UInt8,
        _ curLevel: UInt8,
        _ resolvedPreset: Int32
    ) throws -> muffle_core_cli_CliExecutionPlan {
        var mutableCmd = cmd
        var mutableSpec = spec
        return try BloodRuntime.call {
            muffle_cli_plan_execution(&mutableCmd, &mutableSpec, hasNoise, curLevel, resolvedPreset)
        }
    }

    /// Resolves a CLI preset name or hex code using Blood `muffle_cli_resolve_preset`, cross-checked
    /// independently in pure Swift against the headset's advertised presets (A4-S2-09, A6-S2-06, A7-S2-10).
    /// Normalizes AFTER lowercasing so uppercase decomposed sequences (e.g. `J + U+030C` -> `ǰ`,
    /// `A + U+030A` -> `å`) compose canonically identically on both sides of the FFI bridge.
    public static func resolvePreset(
        _ text: String,
        capability: EqualizerCapability?,
        bloodResolver: BloodPresetResolver = CLICommandGuard.bloodResolvePreset
    ) -> UInt8? {
        guard let presets = capability?.presets, !presets.isEmpty else { return nil }
        let normalizedQuery = text.lowercased().precomposedStringWithCanonicalMapping
        let swiftExpected: UInt8? = {
            if let named = presets.first(where: {
                $0.name.lowercased().precomposedStringWithCanonicalMapping == normalizedQuery
            }) { return named.code }
            let digits = normalizedQuery.hasPrefix("0x") ? String(normalizedQuery.dropFirst(2)) : normalizedQuery
            guard let code = UInt8(digits, radix: 16), presets.contains(where: { $0.code == code }) else { return nil }
            return code
        }()
        guard let swiftExpected else { return nil }

        let queryBytes = Array(normalizedQuery.utf8)
        let codes = presets.map(\.code)
        // Pack each preset name with an exact 2-byte big-endian length prefix so embedded NUL bytes
        // never shift subsequent preset name-to-code slots (A12-S2-03).
        var namesPacked: [UInt8] = []
        for p in presets {
            let nameBytes = Array(p.name.lowercased().precomposedStringWithCanonicalMapping.utf8)
            guard nameBytes.count <= 0xFFFF else { return nil }
            namesPacked.append(UInt8((nameBytes.count >> 8) & 0xFF))
            namesPacked.append(UInt8(nameBytes.count & 0xFF))
            namesPacked.append(contentsOf: nameBytes)
        }
        guard let bloodCode = try? bloodResolver(queryBytes, codes, namesPacked),
              bloodCode >= 0, bloodCode <= 255, UInt8(bloodCode) == swiftExpected else {
            return nil
        }
        return swiftExpected
    }

    private static func profileSpecForCLI(_ profile: DeviceProfile) -> muffle_core_wire_ProfileSpec {
        let builtIn: UInt8 = if profile == .discovery { 0 }
        else if profile == .wh1000xm6 { 1 }
        else if profile == .wh1000xm5 { 2 }
        else if profile == .wf1000xm5 { 3 }
        else if profile == .ultWear { 4 }
        else { 255 }
        let eqLayout: UInt8 = switch profile.equalizer {
        case nil: 0
        case .tenBand: 1
        case .clearBassSixBand: 2
        case .ultSixBand: 3
        }
        let (batLayout, batPair, batCase): (UInt8, UInt8, UInt8) = switch profile.battery {
        case nil: (0, 0, 0)
        case .single: (1, 0, 0)
        case .earbuds(let pair, let c): (2, pair, c)
        }
        var b0: UInt64 = 0, b1: UInt64 = 0, b2: UInt64 = 0, b3: UInt64 = 0
        for code in profile.presets {
            if code < 64 { b0 |= (1 &<< UInt64(code)) }
            else if code < 128 { b1 |= (1 &<< UInt64(code - 64)) }
            else if code < 192 { b2 |= (1 &<< UInt64(code - 128)) }
            else { b3 |= (1 &<< UInt64(code - 192)) }
        }
        return muffle_core_wire_ProfileSpec(
            built_in_id: builtIn, noise_sub_type: profile.noiseSubType ?? 0,
            eq_layout: eqLayout, battery_layout: batLayout, battery_pair_sub: batPair, battery_case_sub: batCase,
            has_codec: profile.hasCodec ? 1 : 0, has_dsee: profile.hasDSEE ? 1 : 0,
            has_speak_to_chat: profile.hasSpeakToChat ? 1 : 0, pad0: 0, pad1: 0, pad2: 0,
            preset_bits_0: b0, preset_bits_1: b1, preset_bits_2: b2, preset_bits_3: b3
        )
    }

    private static func bloodCommand(from action: CLIAction) -> muffle_core_cli_CliCommand {
        var cmd = muffle_core_cli_CliCommand(
            kind: 0, is_read_only: action.isReadOnly ? 1 : 0, noise_mode: 0, has_level: 0, level: 0,
            focus_on_voice: 0, dsee_enabled: 0, band_count: 0,
            b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0, b6: 0, b7: 0, b8: 0, b9: 0, pad0: 0, pad1: 0
        )
        switch action {
        case .help: cmd.kind = 1
        case .status: cmd.kind = 2
        case .probe: cmd.kind = 3
        case .noise(let mode, let level, let voice):
            cmd.kind = 4
            cmd.noise_mode = mode == .off ? 0 : (mode == .noiseCancelling ? 1 : 2)
            cmd.has_level = level != nil ? 1 : 0
            cmd.level = UInt8(clamping: level ?? 0)
            cmd.focus_on_voice = voice ? 1 : 0
        case .preset: cmd.kind = 5
        case .bands(let values):
            cmd.kind = 6
            cmd.band_count = UInt8(clamping: values.count)
            let padded = values + Array(repeating: 0, count: max(0, 10 - values.count))
            cmd.b0 = Int8(clamping: padded[0]); cmd.b1 = Int8(clamping: padded[1])
            cmd.b2 = Int8(clamping: padded[2]); cmd.b3 = Int8(clamping: padded[3])
            cmd.b4 = Int8(clamping: padded[4]); cmd.b5 = Int8(clamping: padded[5])
            cmd.b6 = Int8(clamping: padded[6]); cmd.b7 = Int8(clamping: padded[7])
            cmd.b8 = Int8(clamping: padded[8]); cmd.b9 = Int8(clamping: padded[9])
        case .dsee(let enabled):
            cmd.kind = 7
            cmd.dsee_enabled = enabled ? 1 : 0
        }
        return cmd
    }

    /// Independent pure-Swift validation of a raw noise report used before inheriting ambient level (A8-S2-02, A9-S2-02).
    /// On XM6 (`0x19`), requires a complete reproducible non-adaptive observation (`raw[7] == 0, raw[8] == 0`).
    private static func independentVerifiedNoiseLevel(
        rawBody: [UInt8]?,
        profile: DeviceProfile,
        state: HeadsetState
    ) -> Int? {
        guard let sub = profile.noiseSubType,
              let raw = rawBody,
              let current = state.noise else { return nil }
        let expectedLen = sub == 0x19 ? 9 : 7
        guard raw.count == expectedLen,
              (raw[0] == 0x67 || raw[0] == 0x69),
              raw[1] == sub,
              raw[2] == 0x01,
              raw[3] <= 1, raw[4] <= 1, raw[5] <= 1,
              (1...20).contains(raw[6]) else { return nil }
        if sub == 0x19 {
            // XM6 firmware 3.1.5 retains the last Ambient Focus on Voice bit inside Cancel/Off
            // reports (`NoiseControl(body:)` preserves it verbatim while `XM6Noise.reproducible`
            // masks it outside Ambient); check reproducibility and compare against raw fields (A10-S2-03, N10-S2-01).
            guard raw[3] == 1 || raw[4] == 0,
                  raw[7] == 0x00, raw[8] == 0x00,
                  let xm6 = XM6Noise(body: raw),
                  xm6.reproducible != nil,
                  current.mode == xm6.mode,
                  current.ambientLevel == xm6.level,
                  current.focusOnVoice == xm6.voice else { return nil }
        } else {
            let expectedMode: NoiseMode = raw[3] == 0 ? .off : (raw[4] == 1 ? .ambient : .noiseCancelling)
            guard current.mode == expectedMode,
                  current.focusOnVoice == (raw[5] == 1) else { return nil }
        }
        let rawLevel = Int(raw[6])
        guard current.ambientLevel == rawLevel else { return nil }
        return rawLevel
    }

    /// Plans model-specific CLI execution via Blood `muffle_cli_plan_execution`, independently
    /// verified in pure Swift against `action`, `profile`, and live raw noise observations (A4-S2-09, A8-S2-02, A8-S2-09).
    public static func planExecution(
        action: CLIAction,
        profile: DeviceProfile,
        state: HeadsetState,
        hasVerifiedRawNoise: Bool = false,
        rawNoiseBody: [UInt8]? = nil,
        bloodResolver: BloodPresetResolver = CLICommandGuard.bloodResolvePreset,
        bloodPlanner: BloodExecutionPlanner = CLICommandGuard.bloodPlanExecution
    ) -> PlannedExecution {
        let cmd = bloodCommand(from: action)
        let spec = profileSpecForCLI(profile)
        let verifiedLevel: Int? = hasVerifiedRawNoise
            ? independentVerifiedNoiseLevel(rawBody: rawNoiseBody, profile: profile, state: state)
            : nil
        let hasNoise: UInt8 = verifiedLevel != nil ? 1 : 0
        let curLevel = UInt8(clamping: verifiedLevel ?? 0)
        let resolvedPreset: Int32
        if case .preset(let text) = action {
            resolvedPreset = resolvePreset(text, capability: state.equalizerCapability, bloodResolver: bloodResolver).map(Int32.init) ?? -1
        } else {
            resolvedPreset = -1
        }
        guard let plan = try? bloodPlanner(cmd, spec, hasNoise, curLevel, resolvedPreset) else {
            return .error("Refused by CLI safety planner.")
        }

        switch action {
        case .help, .status:
            return plan.action_kind == 1 ? .statusOnly : .error("Refused by CLI safety planner.")
        case .probe:
            return plan.action_kind == 2 ? .probe : .error("Refused by CLI safety planner.")
        case .noise(let mode, let level, let voice):
            guard profile.noiseSubType != nil else { return .refused(.malformedCommand(0x68)) }
            let targetLevel: Int
            if let level {
                guard NoiseControl.levels.contains(level) else {
                    return .error("Refused by CLI safety planner.")
                }
                targetLevel = level
            } else {
                // Inheriting ambient level requires a verified live raw noise report; NEVER invent level 10 (A8-S2-02).
                guard let verifiedLevel else {
                    return .error("Couldn't verify the headphones' current noise setting.")
                }
                targetLevel = verifiedLevel
            }
            let expected = NoiseControl(
                mode: mode,
                focusOnVoice: mode == .ambient && voice,
                ambientLevel: targetLevel
            )
            let expMode: UInt8 = mode == .off ? 0 : (mode == .noiseCancelling ? 1 : 2)
            guard plan.action_kind == 3,
                  plan.noise_mode == expMode,
                  plan.noise_voice == (expected.focusOnVoice ? 1 : 0),
                  Int(plan.noise_level) == expected.ambientLevel else {
                return .error("Refused by CLI safety planner.")
            }
            return .setNoise(expected)
        case .preset(let text):
            guard resolvedPreset >= 0, let code = UInt8(exactly: resolvedPreset) else {
                let names = (state.equalizerCapability?.presets ?? [])
                    .map { "\($0.name) (\(formatHex([$0.code])))" }
                return .error("Unknown preset \"\(text)\". This headset has: \(names.joined(separator: ", "))")
            }
            // Resolved preset disallowed by profile -> match v0.3.0 safety-gate refusal on 0x58 (A8-S2-09).
            guard profile.equalizer != nil, profile.presets.contains(code) else {
                return .refused(.malformedCommand(0x58))
            }
            guard plan.action_kind == 4, plan.preset_code == code else {
                return .error("Refused by CLI safety planner.")
            }
            return .setPreset(code)
        case .bands(let values):
            let maxDB = profile.equalizer.map { Int($0.maxLevel) / 2 } ?? 0
            guard let layout = profile.equalizer, values.count == layout.bandCount,
                  values.allSatisfy({ (-maxDB...maxDB).contains($0) }),
                  plan.action_kind == 5, Int(plan.band_count) == values.count else {
                let expected = profile.equalizer.map {
                    "\($0.bandCount) values, each -\($0.maxLevel / 2)...\($0.maxLevel / 2)"
                } ?? "no manual EQ"
                return .error("This model takes \(expected).")
            }
            let plannedBands = [plan.b0, plan.b1, plan.b2, plan.b3, plan.b4,
                                plan.b5, plan.b6, plan.b7, plan.b8, plan.b9].prefix(values.count).map(Int.init)
            guard plannedBands == values else { return .error("Refused by CLI safety planner.") }
            return .setBands(values)
        case .dsee(let enabled):
            guard profile.hasDSEE else { return .refused(.malformedCommand(0xE8)) }
            guard plan.action_kind == 6, plan.dsee_enabled == (enabled ? 1 : 0) else {
                return .error("Refused by CLI safety planner.")
            }
            return .setDSEE(enabled)
        }
    }

    // MARK: - Blood-backed CLI Formatters (A3-S2-11)

    private static func formatStringWithRetry(
        initialCapacity: Int = 128,
        _ invoke: (UnsafeMutablePointer<UInt8>, Int) -> muffle_core_wire_WireResult
    ) -> String? {
        var buf = [UInt8](repeating: 0, count: max(1, initialCapacity))
        guard let first = try? BloodRuntime.call({
            BloodRuntime.withNonNullOutput(&buf) { ptr, len in invoke(ptr, len) }
        }) else { return nil }
        if first.status == 0, first.written <= UInt64(buf.count) {
            return String(decoding: buf.prefix(Int(first.written)), as: UTF8.self)
        }
        if first.status == 8, first.required > 0, first.required <= 65_536 {
            var grown = [UInt8](repeating: 0, count: Int(first.required))
            guard let second = try? BloodRuntime.call({
                BloodRuntime.withNonNullOutput(&grown) { ptr, len in invoke(ptr, len) }
            }), second.status == 0, second.written <= UInt64(grown.count) else { return nil }
            return String(decoding: grown.prefix(Int(second.written)), as: UTF8.self)
        }
        return nil
    }

    public static func formatHex(_ bytes: [UInt8]) -> String {
        formatStringWithRetry(initialCapacity: max(16, bytes.count * 3)) { outPtr, outLen in
            BloodRuntime.withNonNullInput(bytes) { inPtr, inLen in
                muffle_cli_format_hex(inPtr, inLen, outPtr, outLen)
            }
        } ?? bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    public static func formatNoiseDescription(_ noise: NoiseControl) -> String {
        let modeCode: UInt8 = switch noise.mode {
        case .off: 0
        case .noiseCancelling: 1
        case .ambient: 2
        }
        return formatStringWithRetry(initialCapacity: 64) { ptr, len in
            muffle_cli_format_noise_desc(
                modeCode,
                UInt8(min(max(noise.ambientLevel, 1), 20)),
                noise.focusOnVoice ? 1 : 0,
                ptr, len
            )
        } ?? ""
    }

    public static func formatDSEELine(_ enabled: Bool) -> String {
        formatStringWithRetry(initialCapacity: 64) { ptr, len in
            muffle_cli_format_dsee_line(enabled ? 1 : 0, ptr, len)
        } ?? "  DSEE Extreme   \(enabled ? "on" : "off")"
    }

    public static func formatSpeakToChatLine(_ enabled: Bool) -> String {
        formatStringWithRetry(initialCapacity: 64) { ptr, len in
            muffle_cli_format_speak_line(enabled ? 1 : 0, ptr, len)
        } ?? "  Speak-to-Chat  \(enabled ? "on" : "off") (read-only)"
    }

    /// Formats the complete CLI `status` summary in Blood (`muffle_cli_format_*`), matching
    /// v0.3.0 `muffle` output byte-for-byte.
    public static func describe(_ state: HeadsetState, name: String, profile: DeviceProfile) -> String {
        let titleBytes = Array((state.model ?? name).utf8)
        let verified: UInt8 = profile.status == .verified ? 1 : 0
        var lines: [String] = []
        if let header = formatStringWithRetry(initialCapacity: titleBytes.count + 32, { outPtr, outLen in
            BloodRuntime.withNonNullInput(titleBytes) { inPtr, inLen in
                muffle_cli_format_header(inPtr, inLen, verified, outPtr, outLen)
            }
        }) {
            lines.append(header)
        }

        if let battery = state.battery,
           let line = formatStringWithRetry(initialCapacity: 64, { outPtr, outLen in
               muffle_cli_format_battery(
                   1, UInt8(clamping: battery.percent), battery.charging ? 1 : 0,
                   0, 0, 0, 0, 0, 0, 0, 0, 0,
                   outPtr, outLen
               )
           }) {
            lines.append(line)
        }

        if let buds = state.earbuds,
           let line = formatStringWithRetry(initialCapacity: 96, { outPtr, outLen in
               muffle_cli_format_battery(
                   0, 0, 0,
                   buds.left != nil ? 1 : 0, UInt8(clamping: buds.left?.percent ?? 0), buds.left?.charging == true ? 1 : 0,
                   buds.right != nil ? 1 : 0, UInt8(clamping: buds.right?.percent ?? 0), buds.right?.charging == true ? 1 : 0,
                   buds.chargingCase != nil ? 1 : 0, UInt8(clamping: buds.chargingCase?.percent ?? 0), buds.chargingCase?.charging == true ? 1 : 0,
                   outPtr, outLen
               )
           }) {
            lines.append(line)
        }

        if let codec = state.codec {
            let val = Array(codec.name.utf8)
            if let line = formatStringWithRetry(initialCapacity: 64, { outPtr, outLen in
                BloodRuntime.withNonNullInput(val) { inPtr, inLen in
                    muffle_cli_format_labeled_line(0, inPtr, inLen, outPtr, outLen)
                }
            }) { lines.append(line) }
        }

        if let firmware = state.firmware {
            let val = Array(firmware.utf8)
            if let line = formatStringWithRetry(initialCapacity: 64, { outPtr, outLen in
                BloodRuntime.withNonNullInput(val) { inPtr, inLen in
                    muffle_cli_format_labeled_line(1, inPtr, inLen, outPtr, outLen)
                }
            }) { lines.append(line) }
        }

        if let noise = state.noise {
            let desc = Array(formatNoiseDescription(noise).utf8)
            if let line = formatStringWithRetry(initialCapacity: 96, { outPtr, outLen in
                BloodRuntime.withNonNullInput(desc) { inPtr, inLen in
                    muffle_cli_format_labeled_line(2, inPtr, inLen, outPtr, outLen)
                }
            }) { lines.append(line) }
        }

        if let eq = state.equalizer {
            let presetName = state.equalizerCapability?.presets.first { $0.code == eq.preset }?.name
                ?? EqualizerPreset(code: eq.preset).name
            let presetBytes = Array(presetName.utf8)
            let hasClearBass: UInt8 = profile.equalizer?.hasClearBass == true ? 1 : 0
            let freqs: [Int32] = (state.bandFrequencies ?? []).map { Int32(clamping: $0) }
            let bands: [Int32] = eq.bands.map { Int32(clamping: $0) }
            if let line = formatStringWithRetry(initialCapacity: 192, { outPtr, outLen in
                BloodRuntime.withNonNullInput(presetBytes) { pPtr, pLen in
                    BloodRuntime.withNonNullInt32Input(freqs) { fPtr, fLen in
                        BloodRuntime.withNonNullInt32Input(bands) { bPtr, bLen in
                            muffle_cli_format_eq_line(pPtr, pLen, hasClearBass, fPtr, fLen, bPtr, bLen, outPtr, outLen)
                        }
                    }
                }
            }) { lines.append(line) }
        }

        if let dsee = state.dsee { lines.append(formatDSEELine(dsee)) }
        if let speak = state.speakToChat { lines.append(formatSpeakToChatLine(speak)) }
        return lines.joined(separator: "\n")
    }

    /// Pure-Swift independent argument parser (zero Blood calls) matching exact v0.3.0 semantics.
    private static func independentParse(_ args: [String]) -> CLIAction? {
        guard let command = args.first else { return nil }
        if command == "help" || command == "-h" || command == "--help" {
            return .help
        }
        let rest = Array(args.dropFirst())
        switch (command, rest.first) {
        case ("status", nil):
            return .status
        case ("probe", nil):
            return .probe
        case ("noise", "off") where rest.count == 1:
            return .noise(.off, level: nil, voice: false)
        case ("noise", "nc") where rest.count == 1:
            return .noise(.noiseCancelling, level: nil, voice: false)
        case ("noise", "ambient"):
            var level: Int?
            var voice = false
            for word in rest.dropFirst() {
                if word == "voice", !voice {
                    voice = true
                } else if let value = Int(word), level == nil, NoiseControl.levels.contains(value) {
                    level = value
                } else {
                    return nil
                }
            }
            return .noise(.ambient, level: level, voice: voice)
        case ("eq", "preset") where rest.count >= 2:
            return .preset(rest.dropFirst().joined(separator: " "))
        case ("eq", "bands"):
            let rawValues = rest.dropFirst()
            let values = rawValues.compactMap(Int.init)
            guard [6, 10].contains(values.count), values.count == rawValues.count,
                  values.allSatisfy({ (-10...10).contains($0) }) else { return nil }
            return .bands(values)
        case ("dsee", "on") where rest.count == 1:
            return .dsee(true)
        case ("dsee", "off") where rest.count == 1:
            return .dsee(false)
        default:
            return nil
        }
    }
}
