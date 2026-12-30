import MuffleLink
import SwiftUI

struct QuickListenControls: NSViewRepresentable {
    let controls: SceneController
    let busy: Bool
    let source: SceneController.HoldSource?

    func makeNSView(context: Context) -> NativeQuickListenRow {
        NativeQuickListenRow(controller: controls)
    }

    func updateNSView(_ view: NativeQuickListenRow, context: Context) {
        view.sync()
    }

    static func dismantleNSView(_ view: NativeQuickListenRow, coordinator: ()) {
        view.releaseIfNeeded()
    }
}

struct CremaHistory: NSViewRepresentable {
    let controls: SceneController
    let revision: UInt64
    @State private var period = 0

    func makeNSView(context: Context) -> NativeHistoryPanelView {
        let view = NativeHistoryPanelView(metrics: controls.metrics) { controls.showHistory = false }
        view.onPeriodChange = { period += 1 }
        return view
    }

    func updateNSView(_ view: NativeHistoryPanelView, context: Context) {
        _ = period
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeHistoryPanelView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 100 else { return nil }
        return CGSize(width: width, height: nsView.syncAndLayout(width: width))
    }
}
