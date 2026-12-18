import AppKit
import MuffleWire
import SwiftUI
import Testing
@testable import MuffleApp

@MainActor
@Suite("Metrics SwiftUI views")
struct MetricsViewTests {

    @Test("Public integration API contract compiles with exact expected signatures")
    func publicIntegrationAPIContract() {
        // Compile-time check for init(sample: Bool = false) without touching live host store/CoreAudio.
        let defaultFactory: @MainActor () -> ListeningMetrics = { ListeningMetrics() }
        let explicitFalseFactory: @MainActor () -> ListeningMetrics = { ListeningMetrics(sample: false) }
        _ = (defaultFactory, explicitFalseFactory)

        let sampleMetrics = ListeningMetrics(sample: true)
        defer { sampleMetrics.stop() }

        let connectFn: (String?) -> Void = sampleMetrics.connect
        let sampleBatteryFn: (Battery) -> Void = sampleMetrics.sampleBattery
        let stopFn: () -> Void = sampleMetrics.stop
        sampleMetrics.onRefreshBattery = {}

        let _: String = sampleMetrics.todayLabel
        let _: String? = sampleMetrics.batteryLabel
        let _: String? = sampleMetrics.batteryDetail
        let _ = HistoryView(metrics: sampleMetrics, onBack: {})
        let _ = MetricsSettingsView(metrics: sampleMetrics)

        sampleBatteryFn(Battery(percent: 62, charging: false))
        connectFn(nil)
        stopFn()
        #expect(sampleMetrics.connectedDeviceID == nil)
    }

    @Test("HistoryView fits within 296pt width in sample, empty, paused, and unsupported states")
    func historyViewFits296pt() throws {
        // 1. Sample mode
        let sample = ListeningMetrics(sample: true)
        defer { sample.stop() }
        let sampleHost = NSHostingView(rootView:
            HistoryView(metrics: sample, onBack: {})
                .frame(width: 296)
        )
        sampleHost.layoutSubtreeIfNeeded()
        #expect(sampleHost.fittingSize.width <= 296.5)
        #expect(sampleHost.fittingSize.height > 150)

        // 2. Paused sample state
        if let id = sample.activeDevice?.id {
            sample.setHistoryPaused(true, for: id)
            sample.setBatteryPaused(true, for: id)
        }
        sampleHost.layoutSubtreeIfNeeded()
        #expect(sampleHost.fittingSize.width <= 296.5)

        // 3. Unsupported OS + empty state
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = FakeCoreAudioBackend()
        backend.supportStatus = .unsupported(reason: "Requires macOS 14.2 or later for output activity signals.")
        let unsupported = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: FakeMetricsClock(),
            audioBackend: backend
        )
        defer { unsupported.stop() }

        let unsupportedHost = NSHostingView(rootView:
            HistoryView(metrics: unsupported, onBack: {})
                .frame(width: 296)
        )
        unsupportedHost.layoutSubtreeIfNeeded()
        #expect(unsupportedHost.fittingSize.width <= 296.5)
        #expect(unsupportedHost.fittingSize.height > 120)
    }

    @Test("MetricsSettingsView lays out cleanly offline with empty and populated devices")
    func settingsViewOfflineLayout() throws {
        // 1. Sample mode (populated device + sample reset)
        let sample = ListeningMetrics(sample: true)
        defer { sample.stop() }
        let sampleHost = NSHostingView(rootView:
            MetricsSettingsView(metrics: sample)
                .frame(width: 360)
        )
        sampleHost.layoutSubtreeIfNeeded()
        #expect(sampleHost.fittingSize.width <= 360.5)
        #expect(sampleHost.fittingSize.height > 150)

        // 2. Empty real mode (no headsets connected yet)
        let dir = try makeTempMetricsDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = ListeningMetrics(
            store: MetricsStore(baseDirectory: dir),
            clock: FakeMetricsClock(),
            audioBackend: FakeCoreAudioBackend()
        )
        defer { empty.stop() }
        let emptyHost = NSHostingView(rootView:
            MetricsSettingsView(metrics: empty)
                .frame(width: 360)
        )
        emptyHost.layoutSubtreeIfNeeded()
        #expect(emptyHost.fittingSize.width <= 360.5)
        #expect(emptyHost.fittingSize.height > 60)
    }
}
