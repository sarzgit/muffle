import Foundation
import Testing
@testable import MuffleApp

@Suite("History labels")
struct MetricsHistoryLabelTests {
    @Test("VoiceOver distinguishes a visible subminute duration from zero and a full minute")
    func spokenDurationBoundaries() {
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 0) == "0 minutes")
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 0.99) == "0 minutes")
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 1) == "less than a minute")
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 59.99) == "less than a minute")
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 60) == "1 minute")
        #expect(MetricsDurationFormatter.spokenDuration(seconds: 3660) == "1 hour 1 minute")
    }

    @Test("Labels follow the supplied locale and local week after the London spring clock change")
    func localDateLabels() throws {
        // Sunday in UTC, already Monday in London. That Monday starts a week spanning two months.
        let now = try #require(ISO8601DateFormatter().date(from: "2026-03-29T23:30:00Z"))
        let london = try #require(TimeZone(identifier: "Europe/London"))
        let utc = try #require(TimeZone(secondsFromGMT: 0))

        let week = HistoryAggregator.summary(for: .week, buckets: [], now: now, timeZone: london)
        #expect(week.rangeLabel == "30 Mar-5 Apr · This Mac")
        #expect(week.bars.first?.detailLabel == "Mon 30 Mar")
        #expect(week.bars.last?.detailLabel == "Sun 5 Apr")

        let french = Locale(identifier: "fr_FR")
        let day = HistoryAggregator.summary(for: .day, buckets: [], now: now, timeZone: utc, locale: french)
        #expect(day.rangeLabel == "29 mars · This Mac")

        let month = HistoryAggregator.summary(for: .month, buckets: [], now: now, timeZone: london)
        #expect(month.rangeLabel == "March · through 30 Mar · This Mac")
        #expect(month.bars.last?.detailLabel == "29-31 Mar")

        let utcWeek = HistoryAggregator.summary(for: .week, buckets: [], now: now, timeZone: utc)
        #expect(utcWeek.rangeLabel == "23-29 Mar · This Mac")
    }
}
