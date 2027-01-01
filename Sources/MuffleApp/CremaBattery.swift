import AppKit
import MuffleWire
import SwiftUI

enum BatteryPresentation {
    static func symbol(_ battery: Battery) -> String {
        if let pres = BloodUIStateBridge.batteryPresentation(percent: battery.percent, charging: battery.charging, isDarkDome: false) {
            switch pres.symbol_code {
            case 0: return "battery.100percent.bolt"
            case 1: return "battery.0percent"
            case 2: return "battery.25percent"
            case 3: return "battery.50percent"
            case 4: return "battery.75percent"
            default: return "battery.100percent"
            }
        }
        if battery.charging { return "battery.100percent.bolt" }
        switch battery.percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    static func color(_ battery: Battery) -> NSColor {
        if let pres = BloodUIStateBridge.batteryPresentation(percent: battery.percent, charging: battery.charging, isDarkDome: false) {
            if battery.charging { return Theme.nsText }
            switch pres.panel_color_code {
            case 2: return Theme.nsCritical
            case 1: return Theme.nsWarning
            default: return Theme.nsSecondary
            }
        }
        if battery.charging { return Theme.nsText }
        if battery.percent <= 15 { return Theme.nsCritical }
        if battery.percent <= 30 { return Theme.nsWarning }
        return Theme.nsSecondary
    }
}

/// Computed with the forecast. Finishing five checks is distinct from passing them.
enum BatteryCalibrationPhase: Equatable, Sendable {
    case calibrating(completed: Int, checking: Bool)
    case rechecking(accurate: Int?, checking: Bool)
    case complete

    var title: String {
        let total = BatteryCalibrationReport.requiredRuns
        switch self {
        case .calibrating(let count, _): return "Calibrating \(count)/\(total)"
        case .rechecking(let accurate?, _): return "Rechecking · \(accurate)/\(total) accurate"
        case .rechecking(nil, _): return "Rechecking estimates"
        case .complete: return "Calibration complete"
        }
    }
}

enum BatteryIndicator: Equatable {
    case learning, calibrating(Int), calibrated, paused, rechecking
}

extension BatteryForecastEvaluation {
    var indicator: BatteryIndicator? {
        if let res = BloodUIStateBridge.batteryIndicator(phase: phase, hasRange: rangeHours != nil, suppression: suppressionReason) {
            switch res.indicator_kind {
            case 1: return .learning
            case 2: return .calibrating(Int(res.completed_or_done))
            case 3: return .calibrated
            case 4: return .paused
            case 5: return .rechecking
            default: return nil
            }
        }
        if suppressionReason == .paused { return .paused }
        switch phase {
        case .complete: return .calibrated
        case .rechecking: return .rechecking
        case .calibrating(let count, let checking):
            if count > 0 || checking || rangeHours != nil { return .calibrating(count) }
            if suppressionReason == .charging || suppressionReason == .lowBattery { return nil }
            return .learning
        case nil: return nil
        }
    }

    var progressSteps: (done: Int, total: Int)? {
        if let res = BloodUIStateBridge.batteryIndicator(phase: phase, hasRange: rangeHours != nil, suppression: suppressionReason) {
            return res.has_progress != 0 ? (Int(res.completed_or_done), Int(res.total_steps)) : nil
        }
        switch indicator {
        case .calibrating(let count): return (count, BatteryCalibrationReport.requiredRuns)
        case .learning:
            if case .learning(let count, let total) = suppressionReason, total > 0 {
                return (count, total)
            }
            return nil
        default: return nil
        }
    }

    var progressTitle: String {
        switch indicator {
        case .calibrating(let count):
            return "Calibrating · \(count) of \(BatteryCalibrationReport.requiredRuns) checks"
        case .calibrated, .rechecking: return phase?.title ?? ""
        case .learning:
            if case .learning(let count, let total) = suppressionReason {
                return "Learning discharge rate \(count)/\(total)"
            }
            return "Learning discharge rate"
        case .paused: return "Learning paused"
        case nil:
            switch suppressionReason {
            case .optedOut: return "Battery forecast off"
            case .staleReading: return "Reading out of date"
            case .charging: return "Charging"
            case .lowBattery: return "Low battery"
            default: return "Waiting for a reading"
            }
        }
    }

    var progressExplanation: String {
        switch suppressionReason {
        case .optedOut: return "Turn on “Learn discharge rate” in Battery settings to get estimates."
        case .paused: return "Resume learning in Battery settings to update estimates."
        case .staleReading, .waitingForReading, .disconnected:
            return "Muffle needs a fresh battery reading before it can estimate time left."
        case .charging: return "Estimates are unavailable while charging."
        case .lowBattery: return "Forecasts stop at 10% battery."
        case .excessiveUncertainty, .nonPositiveRate:
            return "There isn’t a reliable estimate for the time left."
        case .highVariation:
            return "Battery use has varied too much for a reliable range."
        case .learning: return "Keep listening with your Mac awake and connected to collect readings."
        default: break
        }
        switch phase {
        case .complete: return "At least 4 of the last 5 checks matched the forecast."
        case .calibrating(_, true), .rechecking(_, true):
            return "Check in progress. Keep your Mac awake and connected until 10%."
        case .rechecking: return "Recent checks were too uncertain. Muffle will check again as you listen."
        default: return "Checks start between 20% and 30%. Keep your Mac awake and connected until 10%."
        }
    }
}

struct BatteryMark: View {
    let indicator: BatteryIndicator

    var body: some View {
        Group {
            switch indicator {
            case .learning:
                Circle().strokeBorder(style: StrokeStyle(lineWidth: 1.7, lineCap: .round, dash: [0.1, 3.2]))
            case .calibrating(let count):
                let portion = CGFloat(count) / CGFloat(BatteryCalibrationReport.requiredRuns)
                ZStack {
                    Circle().strokeBorder(lineWidth: 1.5).opacity(0.45)
                    Circle().inset(by: 0.9).trim(from: 0, to: portion)
                        .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Circle().frame(width: 2.4, height: 2.4)
                }
            case .calibrated: Image(systemName: "clock.badge.checkmark")
            case .paused: Image(systemName: "pause.circle")
            case .rechecking: Image(systemName: "arrow.triangle.2.circlepath")
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .frame(width: 13, height: 13)
        .accessibilityHidden(true)
    }
}

struct BatteryDetails: View {
    let percent: Int
    let charging: Bool
    let evaluation: BatteryForecastEvaluation?
    let settings: () -> Void
    @Environment(\.panelTheme) private var theme

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Battery \(percent)%").bold()
                Spacer()
                if let age = evaluation?.readingAge {
                    Text(age).font(.caption).foregroundStyle(p.text.opacity(0.75))
                }
            }
            if charging && (evaluation?.suppressionReason != .charging || evaluation?.indicator != nil) {
                Text("Charging")
            }
            if let evaluation {
                BatteryProgressView(evaluation: evaluation)
                Button("Battery settings", action: settings).buttonStyle(.bordered)
            }
        }
        .padding().frame(width: 274).fixedSize(horizontal: false, vertical: true)
        .background(p.ground).foregroundStyle(p.text)
        .environment(\.colorScheme, .dark)
    }
}

private struct BatteryProgressView: View {
    let evaluation: BatteryForecastEvaluation
    @Environment(\.panelTheme) private var theme

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 8) {
            if evaluation.rangeHours != nil, let label = evaluation.label {
                Text(label).font(.body.weight(.medium)).monospacedDigit()
            }
            HStack(spacing: 6) {
                if let indicator = evaluation.indicator { BatteryMark(indicator: indicator) }
                Text(evaluation.progressTitle).font(.callout.weight(.semibold)).monospacedDigit()
            }.foregroundStyle(p.accent)
            if let steps = evaluation.progressSteps {
                HStack(spacing: 4) {
                    ForEach(0..<steps.total, id: \.self) { step in
                        Capsule().fill(step < steps.done ? p.accent : p.text.opacity(0.23))
                    }
                }.frame(height: 4).accessibilityHidden(true)
            }
            Text(evaluation.progressExplanation).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct CalibrationNotice: View {
    @Environment(\.panelTheme) private var theme

    var body: some View {
        let p = theme.palette
        VStack(spacing: 4) {
            Image(systemName: "checkmark.circle.fill").font(.title3).accessibilityHidden(true)
            Text("Battery calibration\ncomplete").font(.caption.weight(.semibold))
                .multilineTextAlignment(.center)
        }
        .frame(width: 128, height: 72)
        .background(p.isDarkDome ? p.slab : p.domeFill, in: RoundedRectangle(cornerRadius: 12))
        .foregroundStyle(p.isDarkDome ? p.slabInk : p.domeInner)
    }
}
