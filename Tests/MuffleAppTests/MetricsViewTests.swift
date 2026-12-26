import AppKit
import SwiftUI
import Testing
@testable import MuffleApp

@MainActor
@Suite("History panel and metrics settings")
struct MetricsViewTests {

    @Test("Native History content fits 296 points when populated, paused, empty and unsupported")
    func historyViewFits296pt() throws {
        func check(_ history: NativeHistoryPanelView, minimum: CGFloat) -> [String] {
            let height = history.syncAndLayout(width: 296)
            #expect(height > minimum)
            history.setFrameSize(NSSize(width: 296, height: height))
            history.layoutSubtreeIfNeeded()
            var labels: [String] = []
            func inspect(_ parent: NSView) {
                for child in parent.subviews where !child.isHidden && !child.frame.isEmpty {
                    let rect = history.convert(child.bounds, from: child)
                    #expect(history.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect), "\(child) outside History")
                    if let field = child as? NSTextField {
                        labels.append(field.stringValue)
                    } else if !(child is NSControl) {
                        inspect(child)
                    }
                }
            }
            inspect(history)
            return labels
        }

        let sample = ListeningMetrics(sample: true)
        defer { sample.stop() }
        let history = NativeHistoryPanelView(metrics: sample, onBack: {})
        let labels = check(history, minimum: 150)
        #expect(!labels.contains("Paused"))
        #expect(labels.contains(sample.historySummary(for: .week).formattedTotal))
        let id = try #require(sample.activeDevice?.id)
        sample.setHistoryPaused(true, for: id)
        sample.setBatteryPaused(true, for: id)
        #expect(check(history, minimum: 150).contains("Paused"))

        for supported in [true, false] {
            let dir = try makeTempMetricsDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let backend = FakeCoreAudioBackend()
            let reason = "Requires macOS 14.2 or later for output activity signals."
            if !supported { backend.supportStatus = .unsupported(reason: reason) }
            let empty = ListeningMetrics(store: MetricsStore(baseDirectory: dir), clock: FakeMetricsClock(), audioBackend: backend)
            defer { empty.stop() }
            let labels = check(NativeHistoryPanelView(metrics: empty, onBack: {}), minimum: 120)
            #expect(labels.contains(supported ? "Connect a supported headset to start." : reason))
            #expect(labels.contains(supported ? "No history" : "Unavailable"))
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
