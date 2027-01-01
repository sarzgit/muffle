import Foundation
import MuffleLink
import MuffleWire

let usage = """
    usage: muffle <command>

      status                         battery, codec, firmware, noise, EQ, DSEE, Speak-to-Chat
      noise off                      noise control off
      noise nc                       noise cancelling
      noise ambient [1-20] [voice]   ambient sound, optional level and Focus on Voice
      eq preset <name or hex code>   switch EQ preset, e.g. "eq preset off", "eq preset A1"
      eq bands <values>              manual curve, one value per band: 10 values -6...6 (WH-1000XM6),
                                     or 6 values -10...10 starting with Clear Bass (WH/WF-1000XM5, ULT WEAR)
      dsee on|off                    DSEE Extreme upscaling
      probe                          raw replies to every read Muffle uses (read-only)

    """

/// Prints and exits with the Blood-classified status code (`muffle_cli_exit_code`) (A8-S2-08).
func fail(_ message: String, outcome: CLIOutcome = .runtimeError) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(CLICommandGuard.exitCode(for: outcome))
}

/// An error raised after the channel is open; thrown (not `exit`) so the channel always closes first.
struct CommandError: Error, CustomStringConvertible {
    let description: String
}

@MainActor
func run(_ args: [String]) async throws -> CLIOutcome {
    // Thin host shim: CLI parsing, target planning, preset resolution, exit-code classification,
    // and status formatting live in Blood (`muffle_core.cli`), cross-checked independently in Swift.
    guard let action = CLICommandGuard.parseAndVerify(args) else { fail(usage, outcome: .usageError) }
    if case .help = action {
        print(usage)
        return .help
    }

    let session: HeadsetSession
    if case .probe = action { session = try await HeadsetSession.openForProbe() }
    else { session = try await HeadsetSession.open() }
    defer { session.close() }

    switch CLICommandGuard.planExecution(
        action: action,
        profile: session.profile,
        state: session.state,
        hasVerifiedRawNoise: session.hasVerifiedLiveNoise,
        rawNoiseBody: session.latestRawNoiseBody
    ) {
    case .statusOnly:
        break
    case .probe:
        print("model: \(session.state.model ?? "?")  profile: \(session.profile.id)")
        for read in try session.verifiedRefreshReads() {
            let reply = try await session.perform(read)
            let reqHex = CLICommandGuard.formatHex(read.body)
            let repHex = reply.map { CLICommandGuard.formatHex($0.body) } ?? "(ACK only)"
            print("\(reqHex)  ->  \(repHex)")
        }
        return .ok
    case .setNoise(let target):
        let inheritsLevel: Bool = if case .noise(_, nil, _) = action { true } else { false }
        try await session.setNoise(target, inheritsLevel: inheritsLevel)
    case .setPreset(let code):
        try await session.selectPreset(code)
    case .setBands(let values):
        try await session.setManualCurve(values)
    case .setDSEE(let enabled):
        try await session.setDSEE(enabled)
    case .refused(let wireErr):
        throw HeadsetError.refused(wireErr)
    case .error(let message):
        throw CommandError(description: message)
    }
    print(CLICommandGuard.describe(session.state, name: session.deviceName, profile: session.profile))
    return .ok
}

let arguments = Array(CommandLine.arguments.dropFirst())
Task { @MainActor in
    do {
        let outcome = try await run(arguments)
        exit(CLICommandGuard.exitCode(for: outcome))
    } catch let error as HeadsetError {
        await HeadsetSession.waitForDrains()
        let outcome: CLIOutcome = if case .refused = error { .refused } else { .runtimeError }
        fail("muffle: \(error)", outcome: outcome)
    } catch {
        await HeadsetSession.waitForDrains()
        fail("muffle: \(error)", outcome: .runtimeError)
    }
}
// IOBluetooth delivers channel callbacks on the main run loop, so keep it running.
RunLoop.main.run()
