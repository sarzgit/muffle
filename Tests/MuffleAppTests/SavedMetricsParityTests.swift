import BloodMuffle
import Foundation
import Testing
@testable import MuffleApp

@MainActor
@Suite("Saved metrics verification", .serialized)
struct SavedMetricsParityTests {
    @Test("Whole-second dates and the legacy calendar and offset spellings preserve their original meaning")
    func calendarBoundaries() throws {
        func read(_ text: String) throws -> Double? {
            let json = #"{"schemaVersion":1,"segments":[{"dropPercent":1,"durationSeconds":12,"recordedAt":"\#(text)"}]}"#
            let file = try BloodMetricsBridge.decodeBatteryJSON(Data(json.utf8), label: "b", supportedVersion: 1)
            return file.segments.first?.recordedAt.timeIntervalSinceReferenceDate
        }
        let cases: [(String, Double)] = [
            ("1969-12-31T23:59:59Z", -978_307_201), ("1970-01-01T00:00:00Z", -978_307_200),
            ("2000-02-29T00:00:00Z", -26_524_800), ("9999-12-31T23:59:59Z", 252_423_993_599),
            ("2024-01-01T00:00:00.125Z", 725_760_000.125), ("2024-01-01T05:30:00+05:30", 725_760_000),
            ("2023-12-31T20:00:00-0400", 725_760_000), ("2024-01-01t00:00:00z", 725_760_000)
        ]
        for (text, seconds) in cases {
            #expect(try read(text) == seconds)
        }
        for invalid in ["2100-02-29T00:00:00Z", "2000-02-29T23:59:60Z"] {
            #expect(throws: MetricsStoreError.unreadableFile(file: "b", reason: "corrupt JSON")) {
                _ = try read(invalid)
            }
        }
        // The original Foundation verifier disagrees with proleptic Gregorian dates during the cutover.
        #expect(throws: MetricsStoreError.unreadableFile(file: "b", reason: "decoded battery JSON content mismatch")) {
            _ = try read("1582-10-05T00:00:00Z")
        }
    }

    @Test("A successful decoder cannot establish trust with one altered history field")
    func historyFaults() throws {
        let json = #"{"buckets":[{"key":{"day":1,"hour":1,"month":1,"utcOffsetSeconds":0,"year":2024},"seconds":12.25}],"schemaVersion":1}"#
        let data = Data(json.utf8)
        let good = try BloodMetricsBridge.decodeHistoryJSON(data, label: "h", supportedVersion: 1)
        let minusZero = Data(json.replacingOccurrences(of: #"Seconds":0"#, with: #"Seconds":-0"#).utf8)
        #expect(try BloodMetricsBridge.decodeHistoryJSON(minusZero, label: "h", supportedVersion: 1) == good)
        try BloodMetricsBridge.validateEncodedHistoryJSON(minusZero, expected: good, label: "h")
        let prior = BloodMetricsBridge.decodeHistoryJSONHook
        defer { BloodMetricsBridge.decodeHistoryJSONHook = prior }
        for field in ["seconds", "offset", "schema"] {
            var modified = good
            switch field {
            case "seconds": modified.buckets[0].seconds += 0.01
            case "offset": modified.buckets[0].key.utcOffsetSeconds = -3600
            default: modified.schemaVersion += 1
            }
            let fault = modified
            BloodMetricsBridge.decodeHistoryJSONHook = { out in
                out[0] = BloodMetricsBridge.toCBucket(fault.buckets[0])
                var result = muffle_core_metrics_JsonCodecResult()
                result.found_version = Int32(fault.schemaVersion)
                result.count = 1
                return result
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.decodeHistoryJSON(data, label: "h", supportedVersion: 1)
            }
            #expect(throws: MetricsStoreError.self) {
                try BloodMetricsBridge.validateEncodedHistoryJSON(data, expected: fault, label: "h")
            }
        }
    }

    @Test("The read verifier rejects subsecond drift while pre-write verification accepts flooring")
    func batteryFaults() throws {
        let json = #"{"lastReading":{"charging":false,"percent":62,"recordedAt":"2024-01-01T00:00:00Z"},"schemaVersion":1,"segments":[{"calibrationCheck":{"actualHoursToEndpoint":3.5,"predictedHighHours":5,"predictedLowHours":2},"dropPercent":1,"durationSeconds":100,"recordedAt":"2024-01-01T00:00:00Z"}]}"#
        let data = Data(json.utf8)
        let good = try BloodMetricsBridge.decodeBatteryJSON(data, label: "b", supportedVersion: 1)
        try #require(good.lastReading != nil && good.segments.first?.calibrationCheck != nil)
        try BloodMetricsBridge.validateEncodedBatteryJSON(data, expected: good, label: "b")
        let prior = BloodMetricsBridge.decodeBatteryJSONHook
        defer { BloodMetricsBridge.decodeBatteryJSONHook = prior }
        func reject(_ fault: BatteryStoreFile, toleratesFloor: Bool = false) throws {
            BloodMetricsBridge.decodeBatteryJSONHook = { out in
                out[0] = BloodMetricsBridge.toCSegmentStrict(fault.segments[0])!
                var result = muffle_core_metrics_JsonCodecResult()
                result.found_version = Int32(fault.schemaVersion)
                result.count = 1
                if let last = fault.lastReading {
                    result.has_last_reading = 1
                    result.last_percent = Int32(last.percent)
                    result.last_charging = last.charging ? 1 : 0
                    result.last_recorded_ref = last.recordedAt.timeIntervalSinceReferenceDate
                }
                return result
            }
            #expect(throws: MetricsStoreError.self) {
                _ = try BloodMetricsBridge.decodeBatteryJSON(data, label: "b", supportedVersion: 1)
            }
            if toleratesFloor {
                try BloodMetricsBridge.validateEncodedBatteryJSON(data, expected: fault, label: "b")
            } else {
                #expect(throws: MetricsStoreError.self) {
                    try BloodMetricsBridge.validateEncodedBatteryJSON(data, expected: fault, label: "b")
                }
            }
        }
        let changes: [(inout BatteryStoreFile) -> Void] = [
            { $0.lastReading?.charging.toggle() }, { $0.lastReading?.percent += 1 }, { $0.lastReading = nil },
            { $0.segments[0].dropPercent += 1 }, { $0.segments[0].durationSeconds += 0.01 },
            { $0.segments[0].calibrationCheck?.actualHoursToEndpoint += 0.01 },
            { $0.segments[0].calibrationCheck?.predictedHighHours += 1 },
            { $0.segments[0].calibrationCheck?.predictedLowHours -= 1 }, { $0.segments[0].calibrationCheck = nil },
            { $0.schemaVersion += 1 }
        ]
        for change in changes {
            var fault = good
            change(&fault)
            try reject(fault)
        }
        for drift in [0.5, 1.5] {
            var row = good
            row.segments[0].recordedAt.addTimeInterval(drift)
            try reject(row, toleratesFloor: drift < 1)
            var reading = good
            reading.lastReading?.recordedAt.addTimeInterval(drift)
            try reject(reading, toleratesFloor: drift < 1)
        }
    }

    @Test("Legacy nulls and unknown keys survive fallback without accepting trailing data or duplicate schema")
    func legacyBattery() throws {
        let base = #"{"schemaVersion":1,"segments":[{"dropPercent":1,"durationSeconds":1,"recordedAt":"2024-01-01T00:00:00Z"}]}"#
        func read(_ text: String) throws -> BatteryStoreFile {
            try BloodMetricsBridge.decodeBatteryJSON(Data(text.utf8), label: "b", supportedVersion: 1)
        }
        let expected = try read(base)
        for prefix in [#""lastReading":null,"#, #""extra":true,"#] {
            let text = "{" + prefix + base.dropFirst()
            #expect(try read(text) == expected)
            try BloodMetricsBridge.validateEncodedBatteryJSON(Data(text.utf8), expected: expected, label: "b")
        }
        let nullable = base.replacingOccurrences(of: #"{"dropPercent""#, with: #"{"calibrationCheck":null,"dropPercent""#)
        #expect(try read(nullable) == expected)
        try BloodMetricsBridge.validateEncodedBatteryJSON(Data(nullable.utf8), expected: expected, label: "b")
        #expect(throws: MetricsStoreError.self) { _ = try read(base + "!") }
        #expect(throws: MetricsStoreError.self) { _ = try read(#"{"schemaVersion":1,"# + base.dropFirst()) }
        #expect(throws: MetricsStoreError.self) {
            try BloodMetricsBridge.validateEncodedBatteryJSON(Data((base + "!").utf8), expected: expected, label: "b")
        }
    }

    @Test("Fractional values on both sides of the short-decimal boundary agree with Foundation")
    func fractionalDigits() throws {
        for digits in [16, 17, 18] {
            let n = "0." + "123456789123456789".prefix(digits)
            let text = #"{"buckets":[{"key":{"day":1,"hour":1,"month":1,"utcOffsetSeconds":0,"year":2024},"seconds":\#(n)}],"schemaVersion":1}"#
            let data = Data(text.utf8)
            let expected = try JSONDecoder().decode(HistoryStoreFile.self, from: data)
            let value = try BloodMetricsBridge.decodeHistoryJSON(data, label: "h", supportedVersion: 1)
            #expect(value.buckets.first?.seconds.bitPattern == expected.buckets.first?.seconds.bitPattern)
            try BloodMetricsBridge.validateEncodedHistoryJSON(data, expected: expected, label: "h")
        }
    }

    // Exact decimal for 2^-1075, halfway from zero to Double.leastNonzeroMagnitude.
    private var halfway: String {
        var digits = [1]
        for _ in 0..<1075 {
            var carry = 0
            for i in digits.indices {
                let n = digits[i] * 5 + carry
                digits[i] = n % 10
                carry = n / 10
            }
            if carry != 0 { digits.append(carry) }
        }
        return "0." + String(repeating: "0", count: 1075 - digits.count) + digits.reversed().map(String.init).joined()
    }

    @Test("A nonzero decimal that rounds to zero cannot bypass Foundation verification")
    func decimalUnderflow() throws {
        // Double.init accepts this as zero. JSONDecoder rejects it as unrepresentable.
        let tiny = "0." + String(repeating: "0", count: 323) + "1"
        let zero = "0." + String(repeating: "0", count: 324)
        let key = HourBucketKey(year: 2024, month: 1, day: 1, hour: 1, utcOffsetSeconds: 0)
        let history = HistoryStoreFile(buckets: [HourBucket(key: key, seconds: 0)])
        let date = Date(timeIntervalSince1970: 1_704_067_200)
        let check = BatteryHeldOutRun(predictedLowHours: 2, predictedHighHours: 5, actualHoursToEndpoint: 0)
        let duration = BatteryStoreFile(segments: [.init(recordedAt: date, durationSeconds: 0, dropPercent: 1)])
        let calibration = BatteryStoreFile(segments: [
            .init(recordedAt: date, durationSeconds: 100, dropPercent: 1, calibrationCheck: check)
        ])
        let h = #"{"buckets":[{"key":{"day":1,"hour":1,"month":1,"utcOffsetSeconds":0,"year":2024},"seconds":$}],"schemaVersion":1}"#
        let b = #"{"schemaVersion":1,"segments":[{"dropPercent":1,"durationSeconds":$,"recordedAt":"2024-01-01T00:00:00Z"}]}"#
        let c = #"{"schemaVersion":1,"segments":[{"calibrationCheck":{"actualHoursToEndpoint":$,"predictedHighHours":5,"predictedLowHours":2},"dropPercent":1,"durationSeconds":100,"recordedAt":"2024-01-01T00:00:00Z"}]}"#
        func bytes(_ template: String, _ number: String) -> Data {
            Data(template.replacingOccurrences(of: "$", with: number).utf8)
        }

        let tie = bytes(h, halfway)
        #expect(throws: MetricsStoreError.self) {
            _ = try BloodMetricsBridge.decodeHistoryJSON(tie, label: "h", supportedVersion: 1)
        }
        #expect(throws: MetricsStoreError.self) {
            try BloodMetricsBridge.validateEncodedHistoryJSON(tie, expected: history, label: "h")
        }

        #expect(throws: MetricsStoreError.unreadableFile(file: "h", reason: "decoded history JSON failed independent verification")) {
            _ = try BloodMetricsBridge.decodeHistoryJSON(bytes(h, tiny), label: "h", supportedVersion: 1)
        }
        #expect(throws: MetricsStoreError.writeFailed(file: "h", reason: "encoded history JSON failed schema validation")) {
            try BloodMetricsBridge.validateEncodedHistoryJSON(bytes(h, tiny), expected: history, label: "h")
        }
        #expect(try BloodMetricsBridge.decodeHistoryJSON(bytes(h, zero), label: "h", supportedVersion: 1) == history)
        try BloodMetricsBridge.validateEncodedHistoryJSON(bytes(h, zero), expected: history, label: "h")

        for (template, expected) in [(b, duration), (c, calibration)] {
            let input = bytes(template, tiny)
            #expect(throws: MetricsStoreError.unreadableFile(file: "b", reason: "decoded battery JSON failed independent verification")) {
                _ = try BloodMetricsBridge.decodeBatteryJSON(input, label: "b", supportedVersion: 1)
            }
            #expect(throws: MetricsStoreError.writeFailed(file: "b", reason: "encoded battery JSON failed schema validation")) {
                try BloodMetricsBridge.validateEncodedBatteryJSON(input, expected: expected, label: "b")
            }
            let control = bytes(template, zero)
            #expect(try BloodMetricsBridge.decodeBatteryJSON(control, label: "b", supportedVersion: 1) == expected)
            try BloodMetricsBridge.validateEncodedBatteryJSON(control, expected: expected, label: "b")
        }
    }
}
