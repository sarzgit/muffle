import Foundation
import MuffleApp

/// Strictly isolated handle table for Variant B (`Blood/MuffleUI` -> `libMuffleHost.dylib`).
/// Export list (`exports.txt`) exposes ONLY `_muffle_host_*` symbols so zero Blood runtime symbols
/// from `BloodMuffle.xcframework` leak across the dylib boundary into `MuffleBloodUI`.
@MainActor
private enum HostTable {
    static var nextID: UInt64 = 1
    static var entries: [UInt64: MuffleHostEngine] = [:]

    static func insert(_ engine: MuffleHostEngine) -> UInt64 {
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        entries[id] = engine
        return id
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

@_cdecl("muffle_host_create")
public func muffle_host_create(
    _ mode: UInt8,
    _ variantPtr: UnsafePointer<UInt8>?,
    _ variantLen: Int
) -> UInt64 {
    let variant: String
    if let variantPtr, variantLen > 0, variantLen <= 64 {
        let bytes = UnsafeBufferPointer(start: variantPtr, count: variantLen)
        variant = String(decoding: bytes, as: UTF8.self)
    } else if variantLen == 0 {
        variant = "default"
    } else {
        return 0
    }
    return autoreleasepool {
        MainActor.assumeIsolated {
            guard let engine = MuffleHostEngine(mode: mode, variant: variant) else { return 0 }
            return HostTable.insert(engine)
        }
    }
}

@_cdecl("muffle_host_destroy")
public func muffle_host_destroy(_ handle: UInt64) {
    autoreleasepool {
        MainActor.assumeIsolated {
            guard let engine = HostTable.entries.removeValue(forKey: handle) else { return }
            engine.destroy()
        }
    }
}

@_cdecl("muffle_host_wake_fd")
public func muffle_host_wake_fd(_ handle: UInt64) -> Int32 {
    MainActor.assumeIsolated {
        HostTable.entries[handle]?.wakeFD ?? -1
    }
}

@_cdecl("muffle_host_drain_wake")
public func muffle_host_drain_wake(_ handle: UInt64) {
    MainActor.assumeIsolated {
        HostTable.entries[handle]?.drainWake()
    }
}

@_cdecl("muffle_host_poll_state")
public func muffle_host_poll_state(
    _ handle: UInt64,
    _ headerRaw: UnsafeMutableRawPointer?,
    _ expectedSize: UInt64,
    _ eqBands: UnsafeMutablePointer<Int32>?, _ eqBandsLen: Int,
    _ eqFreqs: UnsafeMutablePointer<Int32>?, _ eqFreqsLen: Int,
    _ eqPresets: UnsafeMutablePointer<UInt8>?, _ eqPresetsLen: Int,
    _ historyBars: UnsafeMutablePointer<Double>?, _ historyBarsLen: Int
) -> UInt8 {
    // Reject mismatched size, null/misaligned header pointer, or negative slice lengths before binding.
    guard expectedSize == UInt64(MemoryLayout<MuffleHostHeaderC>.size),
          let raw = headerRaw,
          Int(bitPattern: raw) % MemoryLayout<MuffleHostHeaderC>.alignment == 0 else {
        return 0
    }
    if eqBandsLen < 0 || eqFreqsLen < 0 || eqPresetsLen < 0 || historyBarsLen < 0 {
        return 0
    }
    let hBox = UncheckedBox(value: raw)
    let bBox = UncheckedBox(value: eqBands)
    let fBox = UncheckedBox(value: eqFreqs)
    let pBox = UncheckedBox(value: eqPresets)
    let hbBox = UncheckedBox(value: historyBars)
    return autoreleasepool {
        MainActor.assumeIsolated {
            guard let engine = HostTable.entries[handle] else { return 0 }
            let header = hBox.value.assumingMemoryBound(to: MuffleHostHeaderC.self)
            return engine.pollState(
                header: header,
                expectedSize: expectedSize,
                eqBands: bBox.value, eqBandsLen: eqBandsLen,
                eqFreqs: fBox.value, eqFreqsLen: eqFreqsLen,
                eqPresets: pBox.value, eqPresetsLen: eqPresetsLen,
                historyBars: hbBox.value, historyBarsLen: historyBarsLen
            )
        }
    }
}

@_cdecl("muffle_host_read_text")
public func muffle_host_read_text(
    _ handle: UInt64,
    _ slot: UInt32,
    _ index: UInt32,
    _ outPtr: UnsafeMutablePointer<UInt8>?,
    _ outLen: Int
) -> Int32 {
    guard let outPtr, outLen > 0 else { return 0 }
    let outBox = UncheckedBox(value: outPtr)
    return autoreleasepool {
        MainActor.assumeIsolated {
            guard let engine = HostTable.entries[handle] else { return 0 }
            return engine.readText(slot: slot, index: index, into: outBox.value, len: outLen)
        }
    }
}

@_cdecl("muffle_host_render_3d")
public func muffle_host_render_3d(
    _ handle: UInt64,
    _ hardwareCode: UInt8,
    _ noiseMode: UInt8,
    _ bloodMoon: UInt8,
    _ dtSec: Double,
    _ outPtr: UnsafeMutablePointer<UInt8>?,
    _ outLen: Int
) -> UInt8 {
    guard let outPtr, outLen > 0 else { return 0 }
    let outBox = UncheckedBox(value: outPtr)
    return autoreleasepool {
        MainActor.assumeIsolated {
            guard let engine = HostTable.entries[handle] else { return 0 }
            return engine.render3D(
                hardwareCode: hardwareCode,
                noiseMode: noiseMode,
                bloodMoon: bloodMoon,
                dt: dtSec,
                into: outBox.value,
                byteCount: outLen
            )
        }
    }
}

@_cdecl("muffle_host_3d_drag")
public func muffle_host_3d_drag(_ handle: UInt64, _ phase: UInt8, _ dx: Float, _ dy: Float, _ shift: UInt8) {
    autoreleasepool {
        MainActor.assumeIsolated {
            HostTable.entries[handle]?.drag3D(phase: phase, dx: dx, dy: dy, shift: shift)
        }
    }
}

@_cdecl("muffle_host_connect")
public func muffle_host_connect(_ handle: UInt64) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.connect() }
    }
}

@_cdecl("muffle_host_set_noise")
public func muffle_host_set_noise(
    _ handle: UInt64,
    _ mode: UInt8,
    _ level: Int32,
    _ voice: UInt8,
    _ inheritsLevel: UInt8,
    _ expectedEpoch: UInt32
) {
    autoreleasepool {
        MainActor.assumeIsolated {
            HostTable.entries[handle]?.setNoise(
                modeCode: mode, level: level, voice: voice,
                inheritsLevel: inheritsLevel, expectedEpoch: expectedEpoch
            )
        }
    }
}

@_cdecl("muffle_host_set_eq_curve")
public func muffle_host_set_eq_curve(
    _ handle: UInt64,
    _ bandsPtr: UnsafePointer<Int32>?,
    _ bandCount: Int,
    _ expectedEpoch: UInt32
) {
    guard let bandsPtr, bandCount > 0, bandCount <= 16 else { return }
    let bands = UnsafeBufferPointer(start: bandsPtr, count: bandCount).map(Int.init)
    autoreleasepool {
        MainActor.assumeIsolated {
            HostTable.entries[handle]?.setEQCurve(bands: bands, expectedEpoch: expectedEpoch)
        }
    }
}

@_cdecl("muffle_host_select_preset")
public func muffle_host_select_preset(_ handle: UInt64, _ code: UInt8, _ expectedEpoch: UInt32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.selectPreset(code, expectedEpoch: expectedEpoch) }
    }
}

@_cdecl("muffle_host_set_dsee")
public func muffle_host_set_dsee(_ handle: UInt64, _ enabled: UInt8, _ expectedEpoch: UInt32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.setDSEE(enabled != 0, expectedEpoch: expectedEpoch) }
    }
}

@_cdecl("muffle_host_apply_scene_id")
public func muffle_host_apply_scene_id(
    _ handle: UInt64,
    _ idPtr: UnsafePointer<UInt8>?,
    _ idLen: Int,
    _ expectedEpoch: UInt32
) {
    guard let idPtr, idLen > 0, idLen <= 64 else { return }
    let idString = String(decoding: UnsafeBufferPointer(start: idPtr, count: idLen), as: UTF8.self)
    autoreleasepool {
        MainActor.assumeIsolated {
            HostTable.entries[handle]?.applyScene(idString: idString, expectedEpoch: expectedEpoch)
        }
    }
}

@_cdecl("muffle_host_quick_listen")
public func muffle_host_quick_listen(_ handle: UInt64, _ action: UInt8, _ expectedEpoch: UInt32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.quickListenAction(action, expectedEpoch: expectedEpoch) }
    }
}

@_cdecl("muffle_host_dismiss_issue")
public func muffle_host_dismiss_issue(_ handle: UInt64, _ expectedGeneration: UInt32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.dismissIssue(expectedGeneration: expectedGeneration) }
    }
}

@_cdecl("muffle_host_toggle_theme")
public func muffle_host_toggle_theme(_ handle: UInt64, _ optionDown: UInt8) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.toggleTheme(optionDown: optionDown) }
    }
}

@_cdecl("muffle_host_set_theme")
public func muffle_host_set_theme(_ handle: UInt64, _ code: UInt8) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.setTheme(code) }
    }
}

@_cdecl("muffle_host_set_history_period")
public func muffle_host_set_history_period(_ handle: UInt64, _ code: UInt8) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.setHistoryPeriod(code) }
    }
}

@_cdecl("muffle_host_select_history_bar")
public func muffle_host_select_history_bar(_ handle: UInt64, _ index: Int32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.selectHistoryBar(index) }
    }
}

@_cdecl("muffle_host_select_history_device")
public func muffle_host_select_history_device(_ handle: UInt64, _ index: Int32) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.selectHistoryDevice(index) }
    }
}

@_cdecl("muffle_host_open_settings")
public func muffle_host_open_settings(_ handle: UInt64) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.openSettings() }
    }
}

@_cdecl("muffle_host_check_updates")
public func muffle_host_check_updates(_ handle: UInt64) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.checkUpdates() }
    }
}

@_cdecl("muffle_host_set_panel_visible")
public func muffle_host_set_panel_visible(_ handle: UInt64, _ visible: UInt8) {
    autoreleasepool {
        MainActor.assumeIsolated { HostTable.entries[handle]?.setPanelVisible(visible != 0) }
    }
}
