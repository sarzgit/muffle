import CryptoKit
import Darwin
import Foundation
import MuffleWire

// MARK: - Clock

/// Time source used for local bucketing and monotonic awake duration accounting.
@MainActor
protocol MetricsClock: AnyObject {
    var now: Date { get }
    /// Monotonic awake uptime in seconds (`CLOCK_UPTIME_RAW`), unaffected by wall-clock jumps or sleep.
    var monotonicSeconds: Double { get }
    var timeZone: TimeZone { get }
}

@MainActor
final class SystemMetricsClock: MetricsClock {
    var now: Date { Date() }

    var monotonicSeconds: Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
    }

    var timeZone: TimeZone { TimeZone.autoupdatingCurrent }
}

// MARK: - Privacy-Preserving Device Identity

enum DeviceIdentity {
    /// Normalizes a Bluetooth MAC address to 12 lowercase hexadecimal digits.
    /// Returns nil when the input is not a valid 6-byte Bluetooth address.
    static func normalizeBluetoothAddress(_ raw: String) -> String? {
        let stripped = raw.unicodeScalars.filter { scalar in
            scalar != ":" && scalar != "-" && scalar != " "
        }
        let string = String(String.UnicodeScalarView(stripped)).lowercased()
        guard string.count == 12 else { return nil }
        guard string.unicodeScalars.allSatisfy({
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }) else {
            return nil
        }
        return string
    }

    /// Derives a stable opaque per-device key using HMAC-SHA256 with a local random salt.
    /// Raw Bluetooth addresses are never persisted.
    static func deriveDeviceID(rawAddress: String, salt: Data) -> String {
        let canonical = normalizeBluetoothAddress(rawAddress) ?? rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = SymmetricKey(data: salt)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        // 16 bytes (128 bits) hex is collision-free locally and safe as a directory name.
        return mac.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Checks whether a CoreAudio device UID embeds the normalized 12-hex Bluetooth address
    /// as a delimited token (preventing accidental substring collisions).
    static func uid(_ deviceUID: String, matchesNormalizedAddress normalizedHex: String) -> Bool {
        guard normalizedHex.count == 12 else { return false }
        let lower = deviceUID.lowercased()

        // Extract hex tokens formed by grouping hex digits separated by ':' or '-'.
        // Typical macOS Bluetooth UIDs: "AA-BB-CC-DD-EE-FF:output", "aa:bb:cc:dd:ee:ff", "AppleBluetoothAudioEngine:AA-BB-CC-DD-EE-FF".
        let octets = stride(from: 0, to: 12, by: 2).map { offset -> String in
            let start = normalizedHex.index(normalizedHex.startIndex, offsetBy: offset)
            let end = normalizedHex.index(start, offsetBy: 2)
            return String(normalizedHex[start..<end])
        }
        let candidates = [
            octets.joined(separator: "-"),
            octets.joined(separator: ":"),
            normalizedHex,
        ]
        for candidate in candidates {
            if containsToken(lower, token: candidate) {
                return true
            }
        }
        return false
    }

    private static func containsToken(_ haystack: String, token: String) -> Bool {
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: token, range: searchStart..<haystack.endIndex) {
            let validBefore: Bool = {
                guard range.lowerBound > haystack.startIndex else { return true }
                let prev = haystack[haystack.index(before: range.lowerBound)]
                return !prev.isHexDigit
            }()
            let validAfter: Bool = {
                guard range.upperBound < haystack.endIndex else { return true }
                let next = haystack[range.upperBound]
                return !next.isHexDigit
            }()
            if validBefore && validAfter {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }
}

// MARK: - Listening History Models

/// Local civil hour plus UTC offset, keeping DST fall-back hours and timezone travel unambiguous.
struct HourBucketKey: Codable, Hashable, Comparable, Sendable {
    var year: Int
    var month: Int
    var day: Int
    var hour: Int
    /// Offset from GMT in seconds when this listening occurred.
    var utcOffsetSeconds: Int

    var utcStartDate: Date? {
        utcStartEpochSeconds.map(Date.init(timeIntervalSince1970:))
    }

    /// Pure integer proleptic Gregorian civil-date conversion; avoids allocating Calendar/TimeZone per key.
    var utcStartEpochSeconds: Double? {
        // Persisted values must be safe for integer date arithmetic.
        guard (1...9999).contains(year),
              (-64_800...64_800).contains(utcOffsetSeconds),
              (1...12).contains(month),
              (0...23).contains(hour) else { return nil }
        let maxDay: Int
        switch month {
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        case 4, 6, 9, 11:
            maxDay = 30
        default:
            maxDay = 31
        }
        guard (1...maxDay).contains(day) else { return nil }
        let y = month <= 2 ? year - 1 : year
        let era = y / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        return Double(days) * 86_400.0 + Double(hour) * 3600.0 - Double(utcOffsetSeconds)
    }

    static func < (lhs: HourBucketKey, rhs: HourBucketKey) -> Bool {
        let lhsDate = lhs.utcStartEpochSeconds ?? -.infinity
        let rhsDate = rhs.utcStartEpochSeconds ?? -.infinity
        if lhsDate != rhsDate { return lhsDate < rhsDate }
        return (lhs.year, lhs.month, lhs.day, lhs.hour, lhs.utcOffsetSeconds)
            < (rhs.year, rhs.month, rhs.day, rhs.hour, rhs.utcOffsetSeconds)
    }
}

struct HourBucket: Codable, Equatable, Sendable {
    var key: HourBucketKey
    /// Clamped to `0...3600` seconds.
    var seconds: Double

    static let maxSecondsPerHour: Double = 3600.0

    /// A bucket straddling the retention boundary still belongs in history.
    func isValid(endingOnOrAfter cutoff: Date? = nil) -> Bool {
        guard seconds.isFinite, seconds > 0, let start = key.utcStartDate else { return false }
        guard let cutoff else { return true }
        // Converting the cutoff to Unix seconds can round an expired hour back into range.
        return start.addingTimeInterval(Self.maxSecondsPerHour) >= cutoff
    }
}

enum HistoryPeriod: String, CaseIterable, Identifiable, Sendable {
    case day = "Day"
    case week = "Week"
    case month = "Month"

    var id: String { rawValue }
}

struct HistoryBarItem: Identifiable, Equatable, Sendable {
    var id: String
    /// Short axis tick label (e.g. "08", "W", "1-7").
    var tickLabel: String
    /// Full readable range label for inspection & VoiceOver (e.g. "08:00-12:00", "Wed 16 Dec", "1-7 Dec").
    var detailLabel: String
    var seconds: Double
}

struct HistorySummary: Equatable, Sendable {
    var period: HistoryPeriod
    /// Display range caption, e.g. "18 Dec · This Mac".
    var rangeLabel: String
    var totalSeconds: Double
    var bars: [HistoryBarItem]

    var isEmpty: Bool {
        totalSeconds < 1.0 && bars.allSatisfy { $0.seconds < 1.0 }
    }

    var formattedTotal: String {
        if totalSeconds < 60.0 {
            return totalSeconds >= 1.0 ? "<1m" : "No history"
        }
        return MetricsDurationFormatter.shortDuration(seconds: totalSeconds)
    }
}

enum HistorySupportStatus: Equatable, Sendable {
    case supported
    case unsupported(reason: String)

    var isSupported: Bool {
        if case .supported = self { return true }
        return false
    }

    var unavailableReason: String? {
        if case .unsupported(let reason) = self { return reason }
        return nil
    }
}

// MARK: - Duration Formatting

enum MetricsDurationFormatter {
    /// Short duration such as "2h", "1h 30m", "45m". Returns `""` for under 1 minute unless `showZero` is true.
    static func shortDuration(seconds: Double, showZero: Bool = false) -> String {
        let totalMinutes = Int((max(0, seconds) / 60.0).rounded(.down))
        guard totalMinutes > 0 else {
            return showZero ? "0m" : ""
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 {
            return "\(hours)h \(minutes)m"
        } else if hours > 0 {
            return "\(hours)h"
        } else {
            return "\(minutes)m"
        }
    }

    /// Spoken duration for VoiceOver accessibility values.
    static func spokenDuration(seconds: Double) -> String {
        let totalMinutes = Int((max(0, seconds) / 60.0).rounded(.down))
        guard totalMinutes > 0 else { return seconds >= 1 ? "less than a minute" : "0 minutes" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        var parts: [String] = []
        if hours > 0 {
            parts.append(hours == 1 ? "1 hour" : "\(hours) hours")
        }
        if minutes > 0 {
            parts.append(minutes == 1 ? "1 minute" : "\(minutes) minutes")
        }
        return parts.joined(separator: " ")
    }

    /// Concise relative freshness text for battery readings.
    static func relativeFreshness(ageSeconds: TimeInterval) -> String {
        let clamped = max(0, ageSeconds)
        if clamped < 60 { return "Updated just now" }
        let minutes = Int(clamped / 60)
        if minutes < 60 { return "Updated \(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "Updated \(hours)h ago" }
        let days = hours / 24
        return "Updated \(days)d ago"
    }
}

// MARK: - Battery Learning & Calibration Models

struct BatteryObservation: Equatable, Sendable {
    var percent: Int
    var charging: Bool
    var validFlags: Bool

    init(percent: Int, charging: Bool, validFlags: Bool = true) {
        self.percent = percent
        self.charging = charging
        self.validFlags = validFlags
    }

    init(battery: Battery) {
        self.percent = battery.percent
        self.charging = battery.charging
        self.validFlags = (0...100).contains(battery.percent)
    }

    var isValid: Bool {
        validFlags && (0...100).contains(percent)
    }
}

/// One chronological observed awake interval within a continuous discharge run.
/// Flat polls record `dropPercent == 0` with `durationSeconds > 0` so time is never biased or double-counted.
struct DischargeSegment: Codable, Equatable, Sendable {
    var recordedAt: Date
    var durationSeconds: Double
    var dropPercent: Int
    /// Only present on the first interval crossing 10% after a frozen prediction.
    /// Old files have no checks. Retention and clearing follow the enclosing segment.
    var calibrationCheck: BatteryHeldOutRun? = nil
}

/// An independent discharge group accumulating at least `minDropPerGroupPercent` points across runs.
struct DischargeGroup: Equatable, Sendable {
    var totalDropPercent: Int
    var totalDurationSeconds: Double
    var earliestRecordedAt: Date
    var latestRecordedAt: Date

    var ratePercentPerHour: Double? {
        let hours = totalDurationSeconds / 3600.0
        guard hours > 0, totalDropPercent > 0 else { return nil }
        let rate = Double(totalDropPercent) / hours
        return rate.isFinite && rate > 0 ? rate : nil
    }
}

struct BatteryReadingRecord: Codable, Equatable, Sendable {
    var percent: Int
    var charging: Bool
    var recordedAt: Date
}

struct BatteryHeldOutRun: Codable, Equatable, Sendable {
    var predictedLowHours: Int
    var predictedHighHours: Int
    var actualHoursToEndpoint: Double
}

struct BatteryCalibrationReport: Codable, Equatable, Sendable {
    static let requiredRuns = 5
    var runs: [BatteryHeldOutRun]
    var maxWidthToMidpointRatio: Double

    init(runs: [BatteryHeldOutRun], maxWidthToMidpointRatio: Double = 0.5) {
        self.runs = runs
        self.maxWidthToMidpointRatio = maxWidthToMidpointRatio
    }

    var withinRangeCount: Int {
        runs.filter { run in
            Double(run.predictedLowHours) <= run.actualHoursToEndpoint
                && run.actualHoursToEndpoint <= Double(run.predictedHighHours)
        }.count
    }

    var widthsWithinBound: Bool {
        runs.allSatisfy { run in
            guard run.predictedLowHours > 0, run.predictedHighHours >= run.predictedLowHours else {
                return false
            }
            guard run.actualHoursToEndpoint.isFinite, run.actualHoursToEndpoint > 0 else { return false }
            let midpoint = (Double(run.predictedLowHours) + Double(run.predictedHighHours)) / 2.0
            let width = Double(run.predictedHighHours - run.predictedLowHours)
            return midpoint > 0 && width <= midpoint * maxWidthToMidpointRatio
        }
    }

    /// Requires at least 5 held-out runs, at least 4 of 5 (80%) actual times inside displayed ranges,
    /// and every displayed range width at most half its midpoint.
    var passes: Bool {
        guard runs.count >= Self.requiredRuns else { return false }
        guard widthsWithinBound else { return false }
        return withinRangeCount * 5 >= runs.count * 4
    }
}

enum BatteryCalibrationStatus: Equatable, Sendable {
    case unvalidated
    case validated(BatteryCalibrationReport)

    var isValidated: Bool {
        if case .validated(let report) = self {
            return report.passes
        }
        return false
    }
}

struct BatteryForecastConfig: Equatable, Sendable {
    var targetEndpointPercent: Int = 10
    var requiredGroupCount: Int = 3
    var minDropPerGroupPercent: Int = 10
    /// Maximum unobserved awake interval within a continuous run before splitting.
    var maxUnobservedInterval: TimeInterval = 30 * 60
    /// Coalesced gated read interval when notifications alone are sparse.
    var pollInterval: TimeInterval = 10 * 60
    /// Display freshness limit; readings older than this suppress forecasts until refreshed.
    var displayFreshnessLimit: TimeInterval = 15 * 60
    var sampleRetentionDays: Int = 30
    var maxRateVariationRatio: Double = 2.0
    var maxWidthToMidpointRatio: Double = 0.5
    var calibration: BatteryCalibrationStatus = .unvalidated

    static let `default` = BatteryForecastConfig()
}

enum BatteryForecastSuppressionReason: Equatable, Sendable {
    case optedOut
    case paused
    case disconnected
    case waitingForReading
    case staleReading
    case charging
    case lowBattery
    case learning(completedGroups: Int, requiredGroups: Int)
    case nonPositiveRate
    case highVariation
    case excessiveUncertainty
    case calibrationPending
}

struct BatteryForecastEvaluation: Equatable, Sendable {
    /// Short status or forecast for the panel header (nil when no status/forecast should be shown).
    var label: String?
    /// Last updated timestamp and specific reason or forecast detail.
    var detail: String?
    /// Displayed range when a forecast is published.
    var rangeHours: ClosedRange<Int>?
    var suppressionReason: BatteryForecastSuppressionReason?
    var lastPercent: Int?
    var isCharging: Bool
    var isFresh: Bool
    /// Only valid for a fresh, connected reading with learning enabled.
    var phase: BatteryCalibrationPhase?
    var readingAge: String?
}

// MARK: - Persistence Schemas

struct MetricsDeviceRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String
    /// Stable local display alias (never a raw Bluetooth MAC address).
    var alias: String
    var historyEnabled: Bool
    var historyPaused: Bool
    var batteryEnabled: Bool
    var batteryPaused: Bool
    /// Per-headset UI preference. Older indexes omit it, as do new devices until notified.
    var calibrationNoticeShown: Bool?
    var createdAt: Date
    var lastSeenAt: Date
}

struct MetricsIndexFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int = Self.currentSchemaVersion
    var nextAliasNumber: Int = 1
    var devices: [MetricsDeviceRecord] = []
}

struct HistoryStoreFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int = Self.currentSchemaVersion
    var buckets: [HourBucket] = []
}

struct BatteryStoreFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int = Self.currentSchemaVersion
    var segments: [DischargeSegment] = []
    var lastReading: BatteryReadingRecord?
}
