import AppKit
import BloodBridge
import BloodMuffle
import MuffleWire
import SwiftUI

/// Thin synchronous bridge to `Blood/MuffleCore/ui_state`.
/// Shares exact EQ drag/clamp/changed-band/terrain math, battery presentation, theme palettes,
/// Blood Moon drip kinematics, and history chart scaling between Variant A (SwiftUI) and Variant B (Blood UI).
enum BloodUIStateBridge {
    /// Test-only fault injection hook to verify write-facing EQ calculations fail closed
    /// with zero headset submissions whenever Blood traps or fails (A-S5-17, plan-r6.md:79).
    @MainActor package static var forceWriteFailureForTesting = false

    @MainActor static func eqClampBandChecked(_ gain: Int, limit: Int) -> Int? {
        guard !forceWriteFailureForTesting else { return nil }
        guard let clamped = try? BloodRuntime.call({
            muffle_ui_eq_clamp_band(Int32(clamping: gain), Int32(clamping: limit))
        }) else {
            return nil
        }
        return Int(clamped)
    }

    @MainActor static func eqDragGain(y: CGFloat, height: CGFloat, limit: Int) -> (continuous: CGFloat, snapped: Int)? {
        guard !forceWriteFailureForTesting else { return nil }
        guard let res = try? BloodRuntime.call({
            muffle_ui_eq_drag_gain(Double(y), Double(height), Int32(clamping: limit))
        }), res.valid == 1 else {
            return nil
        }
        return (CGFloat(res.continuous_gain), Int(res.snapped_gain))
    }

    @MainActor static func eqChangedMaskChecked(previous: [Int], current: [Int]) -> UInt32? {
        guard !forceWriteFailureForTesting else { return nil }
        let p = previous.map { Int32(clamping: $0) }
        let c = current.map { Int32(clamping: $0) }
        return try? BloodRuntime.call {
            BloodRuntime.withNonNullInt32Input(p) { pPtr, pLen in
                BloodRuntime.withNonNullInt32Input(c) { cPtr, cLen in
                    muffle_ui_eq_changed_mask(pPtr, pLen, cPtr, cLen)
                }
            }
        }
    }

    static func eqBandFocus(gains: [CGFloat], activeBand: Int?, hasHotAccent: Bool) -> (peak: Int?, hot: Int?) {
        let dGains = gains.map(Double.init)
        let active: Int32 = activeBand.map(Int32.init) ?? -1
        guard let res = try? BloodRuntime.call({
            BloodRuntime.withNonNullBufferInput(dGains, default: 0.0) { ptr, len in
                muffle_ui_eq_band_focus(ptr, len, active, hasHotAccent ? 1 : 0)
            }
        }) else {
            return (nil, nil)
        }
        let peak = res.peak_index >= 0 ? Int(res.peak_index) : nil
        let hot = res.hot_index >= 0 ? Int(res.hot_index) : nil
        return (peak, hot)
    }

    struct TerrainProjection {
        let samples: Int
        let depthSlices: Int
        let bandCount: Int
        let points: [Double]

        func gridPoint(depth d: Int, sample k: Int) -> CGPoint {
            let idx = (d * (samples + 1) + k) * 2
            return CGPoint(x: points[idx], y: points[idx + 1])
        }

        func nodePoint(band i: Int) -> CGPoint {
            let idx = (depthSlices * (samples + 1) + i) * 2
            return CGPoint(x: points[idx], y: points[idx + 1])
        }
    }

    static func eqTerrainProject(
        gains: [CGFloat],
        width: CGFloat,
        height: CGFloat,
        limit: CGFloat,
        samples: Int = 42,
        depthSlices: Int = 9
    ) -> TerrainProjection? {
        let dGains = gains.map(Double.init)
        let required = (depthSlices * (samples + 1) + gains.count) * 2
        guard required > 0 else { return nil }
        var out = [Double](repeating: 0.0, count: required)
        guard let res = try? BloodRuntime.call({
            BloodRuntime.withNonNullBufferInput(dGains, default: 0.0) { inPtr, inLen in
                BloodRuntime.withNonNullBufferOutput(&out, default: 0.0) { outPtr, outLen in
                    muffle_ui_eq_terrain_project(
                        inPtr, inLen,
                        Double(width), Double(height), Double(limit),
                        UInt32(samples), UInt32(depthSlices),
                        outPtr, outLen
                    )
                }
            }
        }), res.status == 0 else {
            return nil
        }
        return TerrainProjection(samples: samples, depthSlices: depthSlices, bandCount: gains.count, points: out)
    }

    static func batteryPresentation(percent: Int, charging: Bool, isDarkDome: Bool) -> muffle_core_ui_state_CBatteryPresentation? {
        try? BloodRuntime.call {
            muffle_ui_battery_presentation(
                Int32(clamping: percent),
                charging ? 1 : 0,
                isDarkDome ? 1 : 0
            )
        }
    }

    static func batteryIndicator(
        phase: BatteryCalibrationPhase?,
        hasRange: Bool,
        suppression: BatteryForecastSuppressionReason?
    ) -> muffle_core_ui_state_CBatteryIndicator? {
        let phaseKind: UInt8
        let completedChecks: Int32
        let checking: UInt8
        switch phase {
        case nil:
            phaseKind = 0; completedChecks = 0; checking = 0
        case .calibrating(let c, let ch):
            phaseKind = 1; completedChecks = Int32(clamping: c); checking = ch ? 1 : 0
        case .rechecking(_, let ch):
            phaseKind = 2; completedChecks = 0; checking = ch ? 1 : 0
        case .complete:
            phaseKind = 3; completedChecks = 5; checking = 0
        }

        let suppKind: UInt8
        let learnDone: Int32
        let learnTotal: Int32
        switch suppression {
        case nil: suppKind = 0; learnDone = 0; learnTotal = 0
        case .optedOut: suppKind = 1; learnDone = 0; learnTotal = 0
        case .paused: suppKind = 2; learnDone = 0; learnTotal = 0
        case .disconnected: suppKind = 3; learnDone = 0; learnTotal = 0
        case .waitingForReading: suppKind = 4; learnDone = 0; learnTotal = 0
        case .staleReading: suppKind = 5; learnDone = 0; learnTotal = 0
        case .charging: suppKind = 6; learnDone = 0; learnTotal = 0
        case .lowBattery: suppKind = 7; learnDone = 0; learnTotal = 0
        case .learning(let c, let t): suppKind = 8; learnDone = Int32(clamping: c); learnTotal = Int32(clamping: t)
        case .nonPositiveRate: suppKind = 9; learnDone = 0; learnTotal = 0
        case .highVariation: suppKind = 10; learnDone = 0; learnTotal = 0
        case .excessiveUncertainty: suppKind = 11; learnDone = 0; learnTotal = 0
        case .calibrationPending: suppKind = 12; learnDone = 0; learnTotal = 0
        }

        return try? BloodRuntime.call {
            muffle_ui_battery_indicator(
                phaseKind, completedChecks, checking,
                hasRange ? 1 : 0, suppKind, learnDone, learnTotal
            )
        }
    }

    static func panelPalette(_ theme: PanelTheme) -> PanelPalette? {
        let code: UInt8 = switch theme {
        case .crema: 0
        case .cremaDark: 1
        case .bloodMoon: 2
        }
        guard let c = try? BloodRuntime.call({ muffle_ui_panel_palette(code) }) else { return nil }
        return PanelPalette(
            ground: Color(hex: c.ground),
            shellBorder: Color(hex: c.shell_border),
            domeInner: Color(hex: c.dome_inner),
            domeMid: Color(hex: c.dome_mid),
            domeOuter: Color(hex: c.dome_outer),
            domeBorder: Color(hex: c.dome_border),
            domeInk: Color(hex: c.dome_ink),
            domeMuted: Color(hex: c.dome_muted),
            domeTrack: Color(hex: c.dome_track),
            domeFill: Color(hex: c.dome_fill),
            domeControlFill: Color(hex: c.dome_control_fill, opacity: Double(c.dome_control_opacity_pct) / 100.0),
            domeControlBorder: Color(hex: c.dome_control_border),
            bay: Color(hex: c.bay),
            bayWell: Color(hex: c.bay_well),
            bayBorder: Color(hex: c.bay_border),
            bayRaised: Color(hex: c.bay_raised),
            text: Color(hex: c.text),
            quiet: Color(hex: c.quiet),
            slab: Color(hex: c.slab),
            slabInk: Color(hex: c.slab_ink),
            accent: Color(hex: c.accent),
            meshLine: Color(hex: c.mesh_line),
            meshFront: Color(hex: c.mesh_front),
            meshNodeFill: Color(hex: c.mesh_node_fill),
            meshStem: Color(hex: c.mesh_stem),
            hotAccent: c.has_hot_accent != 0 ? Color(hex: c.hot_accent) : nil,
            isDarkDome: c.is_dark_dome != 0
        )
    }

    static func bloodMoonFrame(elapsed: CGFloat, width: CGFloat, height: CGFloat) -> muffle_core_ui_state_CBloodMoonFrame? {
        try? BloodRuntime.call {
            muffle_ui_blood_moon_frame(Double(elapsed), Double(width), Double(height))
        }
    }

    static func historyChartLayout(
        barSeconds: [Double],
        selectedIndex: Int?,
        hoveredIndex: Int?
    ) -> (heights: [Double], activeIndex: Int?, maxSeconds: Double, isEmpty: Bool)? {
        var heights = [Double](repeating: 0.0, count: barSeconds.count)
        let sel: Int32 = selectedIndex.map(Int32.init) ?? -1
        let hov: Int32 = hoveredIndex.map(Int32.init) ?? -1
        guard let res = try? BloodRuntime.call({
            BloodRuntime.withNonNullBufferInput(barSeconds, default: 0.0) { inPtr, inLen in
                BloodRuntime.withNonNullBufferOutput(&heights, default: 0.0) { outPtr, outLen in
                    muffle_ui_history_chart_layout(inPtr, inLen, sel, hov, outPtr, outLen)
                }
            }
        }), res.status == 0 else {
            return nil
        }
        let active = res.effective_active >= 0 ? Int(res.effective_active) : nil
        return (heights, active, res.max_seconds, res.is_empty != 0)
    }
}
