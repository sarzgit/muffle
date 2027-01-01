import AppKit
import SwiftUI
import Testing
@testable import MuffleApp

@MainActor
@Suite("History panel and metrics settings")
struct MetricsViewTests {

    @Test("SwiftUI CremaHistory fits 296pt and 376pt when populated, paused, empty and unsupported")
    func historyViewFitsWidths() throws {
        func checkLayout(_ metrics: ListeningMetrics, width: CGFloat, minimumHeight: CGFloat) {
            let host = NSHostingView(
                rootView: CremaHistory(metrics: metrics, onBack: {})
                    .frame(width: width)
                    .environment(\.panelTheme, .crema)
            )
            host.setFrameSize(NSSize(width: width, height: 600))
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            #expect(fit.width <= width + 0.5)
            #expect(fit.height > minimumHeight)
        }

        let sample = ListeningMetrics(sample: true)
        defer { sample.stop() }
        for width in [CGFloat(296), CGFloat(376)] {
            checkLayout(sample, width: width, minimumHeight: 150)
        }
        let populated = HistoryViewPresentation.make(
            metrics: sample, period: .week, selectedBarIndex: nil, hoveredBarIndex: nil
        )
        #expect(!populated.presentation.paused)
        #expect(populated.presentation.primaryText == populated.summary.formattedTotal)
        #expect(!populated.summary.isEmpty)

        let id = try #require(sample.activeDevice?.id)
        sample.setHistoryPaused(true, for: id)
        sample.setBatteryPaused(true, for: id)
        checkLayout(sample, width: 296, minimumHeight: 150)
        let paused = HistoryViewPresentation.make(
            metrics: sample, period: .week, selectedBarIndex: nil, hoveredBarIndex: nil
        )
        #expect(paused.presentation.paused)

        for supported in [true, false] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let backend = FakeCoreAudioBackend()
            let reason = "Requires macOS 14.2 or later for output activity signals."
            if !supported { backend.supportStatus = .unsupported(reason: reason) }
            let empty = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: FakeMetricsClock(), audioBackend: backend)
            defer { empty.stop() }
            checkLayout(empty, width: 296, minimumHeight: 120)
            let state = HistoryViewPresentation.make(
                metrics: empty, period: .week, selectedBarIndex: nil, hoveredBarIndex: nil
            )
            #expect(state.summary.isEmpty)
            #expect(state.presentation.statusMessage == (supported ? "Connect a supported headset to start." : reason))
            #expect(state.presentation.primaryText == (supported ? "No history" : "Unavailable"))
        }
    }

    @Test("MetricsSettingsView fits both a sample headset and an empty library")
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
