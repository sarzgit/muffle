import Foundation
import Testing
@testable import MuffleLink

struct TrafficTests {
    @Test func deletingPreferenceStopsBothDirectionsImmediately() throws {
        let suite = UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        var messages = [String]()
        func exchange() {
            for direction in ["in ", "out"] {
                logTraffic(direction, [0x1A, 0x02], defaults: settings) { messages.append($0) }
            }
        }
        exchange()
        #expect(messages.isEmpty)
        settings.set(true, forKey: "LogTraffic")
        exchange()
        #expect(messages == ["in  1A 02", "out 1A 02"])
        settings.removeObject(forKey: "LogTraffic")
        exchange()
        #expect(messages.count == 2)
    }
}
