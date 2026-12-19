import SwiftUI

/// Interactive listening history chart and battery status card, sized to fit Muffle's 296pt panel column.
struct HistoryView: View {
    let metrics: ListeningMetrics
    let onBack: () -> Void

    @State private var period: HistoryPeriod = .week
    @State private var selectedBarIndex: Int?
    @State private var hoveredBarIndex: Int?
    @FocusState private var chartFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Observe revision so live checkpoints and freshness updates repaint cleanly.
        let _ = metrics.dataRevision
        let device = metrics.activeDevice
        let summary = metrics.historySummary(for: period, deviceID: device?.id)
        let activeBarIndex = selectedBarIndex ?? hoveredBarIndex
        let inspectedBar: HistoryBarItem? = {
            guard let idx = activeBarIndex, summary.bars.indices.contains(idx) else { return nil }
            return summary.bars[idx]
        }()

        VStack(alignment: .leading, spacing: Theme.gap) {
            historyCard(device: device, summary: summary, inspectedBar: inspectedBar, activeBarIndex: activeBarIndex)
            batteryCard(device: device)
            if let error = metrics.storageError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Theme.text)
        .onChange(of: period) { _, _ in
            selectedBarIndex = nil
            hoveredBarIndex = nil
        }
        .onChange(of: metrics.selectedDeviceID) { _, _ in
            selectedBarIndex = nil
            hoveredBarIndex = nil
        }
    }

    // MARK: - History Card

    private func historyCard(
        device: MetricsDeviceRecord?,
        summary: HistorySummary,
        inspectedBar: HistoryBarItem?,
        activeBarIndex: Int?
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.rowGap) {
            headerRow(device: device)
            periodSelector

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let bar = inspectedBar {
                        Theme.label(bar.detailLabel)
                        Spacer(minLength: 4)
                        Text("Total \(summary.formattedTotal)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                            .lineLimit(1)
                    } else {
                        Theme.label(summary.rangeLabel)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Text(primaryDurationText(device: device, summary: summary, inspectedBar: inspectedBar))
                    .help("Estimated active output on this Mac, including calls and brief pauses.")
                    .font(.system(size: 24, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(summary.isEmpty && inspectedBar == nil ? Theme.secondary : Theme.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            .padding(.top, 2)

            if !summary.isEmpty {
                barChart(summary: summary, activeBarIndex: activeBarIndex)
            }

            if let statusMessage = historyStatusMessage(device: device, summary: summary) {
                Text(statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(metrics.isHistorySupported ? Theme.secondary : Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .field()
    }

    private func headerRow(device: MetricsDeviceRecord?) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Back")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(Theme.accent)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to controls")

            Spacer(minLength: 4)

            if metrics.devices.count > 1, let device {
                Menu {
                    ForEach(metrics.devices) { item in
                        Button {
                            metrics.selectedDeviceID = item.id
                        } label: {
                            if item.id == device.id {
                                Label(item.alias, systemImage: "checkmark")
                            } else {
                                Text(item.alias)
                            }
                        }
                    }
                } label: {
                    Text(device.alias)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Headset, \(device.alias)")
            } else {
                Text("Listening History")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }

            if device?.historyPaused == true {
                statusChip("Paused", color: Theme.warning)
            }
        }
    }

    private var periodSelector: some View {
        HStack(spacing: 2) {
            ForEach(HistoryPeriod.allCases) { item in
                let selected = period == item
                Button {
                    if reduceMotion {
                        period = item
                    } else {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            period = item
                        }
                    }
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Theme.text : Theme.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: Theme.radius - 3)
                                    .fill(Theme.fieldRaised)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.rawValue) history")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.radius - 1))
    }

    private func barChart(summary: HistorySummary, activeBarIndex: Int?) -> some View {
        let maxSeconds = max(summary.bars.map(\.seconds).max() ?? 0, 1.0)
        let chartHeight: CGFloat = 94

        return VStack(spacing: 5) {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(Theme.rule)
                    .frame(height: 1)

                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(Array(summary.bars.enumerated()), id: \.element.id) { index, bar in
                        let ratio = bar.seconds > 0 ? max(bar.seconds / maxSeconds, 0.04) : 0
                        let barHeight = CGFloat(ratio) * (chartHeight - 4)
                        let isHighlighted = activeBarIndex == index
                        let isDimmed = activeBarIndex != nil && activeBarIndex != index

                        Button {
                            toggleSelection(index: index)
                        } label: {
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                UnevenRoundedRectangle(
                                    topLeadingRadius: 3,
                                    bottomLeadingRadius: 0,
                                    bottomTrailingRadius: 0,
                                    topTrailingRadius: 3
                                )
                                .fill(barFill(highlighted: isHighlighted, dimmed: isDimmed, hasValue: bar.seconds > 0))
                                .frame(height: max(barHeight, bar.seconds > 0 ? 3 : 0))
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: barHeight)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: chartHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering {
                                hoveredBarIndex = index
                            } else if hoveredBarIndex == index {
                                hoveredBarIndex = nil
                            }
                        }
                        .accessibilityLabel(bar.detailLabel)
                        .accessibilityValue(MetricsDurationFormatter.spokenDuration(seconds: bar.seconds))
                        .accessibilityAddTraits(selectedBarIndex == index ? .isSelected : [])
                    }
                }
            }
            .frame(height: chartHeight)

            HStack(spacing: 6) {
                ForEach(Array(summary.bars.enumerated()), id: \.element.id) { index, bar in
                    Text(bar.tickLabel)
                        .font(.system(size: summary.bars.count <= 5 ? 9 : 10, design: .monospaced))
                        .foregroundStyle(activeBarIndex == index ? Theme.text : Theme.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
        }
        .focusable()
        .focused($chartFocused)
        .focusEffectDisabled()
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(Theme.accent.opacity(chartFocused ? 0.6 : 0), lineWidth: 1)
                .padding(-3)
        )
        .onKeyPress(.leftArrow) { moveSelection(by: -1, count: summary.bars.count) }
        .onKeyPress(.rightArrow) { moveSelection(by: 1, count: summary.bars.count) }
        .onKeyPress(.escape) {
            if selectedBarIndex != nil {
                selectedBarIndex = nil
                return .handled
            }
            return .ignored
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chartAccessibilitySummary(summary: summary))
    }

    // MARK: - Compact Battery Card

    private func batteryCard(device: MetricsDeviceRecord?) -> some View {
        let evaluation = metrics.evaluateBattery(for: device?.id)
        let isConnected = device.map { metrics.isDeviceConnected($0.id) } ?? false

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Battery")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 4)
                if device?.batteryEnabled != true {
                    Text("Off").foregroundStyle(Theme.secondary)
                } else if let percent = evaluation.lastPercent {
                    HStack(spacing: 4) {
                        if evaluation.isCharging && isConnected {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.text)
                        }
                        Text("\(percent)%")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(isConnected ? Theme.text : Theme.secondary)
                    }
                } else {
                    Text(isConnected ? "Reading" : "Offline")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.secondary)
                }
            }

            Text(batteryCardSubtitle(device: device, evaluation: evaluation))
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    // MARK: - Formatting & Helpers

    private func primaryDurationText(
        device: MetricsDeviceRecord?,
        summary: HistorySummary,
        inspectedBar: HistoryBarItem?
    ) -> String {
        if let bar = inspectedBar {
            if bar.seconds < 60.0 {
                return bar.seconds >= 1.0 ? "<1m" : "0m"
            }
            return MetricsDurationFormatter.shortDuration(seconds: bar.seconds, showZero: true)
        }
        if !metrics.isHistorySupported && summary.isEmpty {
            return "Unavailable"
        }
        if device?.historyEnabled == false && summary.isEmpty {
            return "Tracking off"
        }
        return summary.formattedTotal
    }

    private func historyStatusMessage(device: MetricsDeviceRecord?, summary: HistorySummary) -> String? {
        if !metrics.isHistorySupported {
            return metrics.historySupport.unavailableReason ?? "History unavailable on this macOS version."
        }
        guard let device else { return "Connect a supported headset to start." }
        if !device.historyEnabled {
            return summary.isEmpty ? "Enable in Manage > Data." : "Tracking off. Saved history remains visible."
        }
        return nil
    }

    private func batteryCardSubtitle(device: MetricsDeviceRecord?, evaluation: BatteryForecastEvaluation) -> String {
        if let detail = evaluation.detail {
            if let percent = evaluation.lastPercent {
                let prefix = "\(percent)% · "
                if detail.hasPrefix(prefix) { return String(detail.dropFirst(prefix.count)) }
            }
            return detail
        }
        if device?.batteryEnabled == false {
            return "Enable learning in Manage > Data."
        }
        return "Reconnect to refresh"
    }

    private func barFill(highlighted: Bool, dimmed: Bool, hasValue: Bool) -> Color {
        guard hasValue else { return Color.clear }
        if highlighted { return Theme.text }
        if dimmed { return Theme.accent.opacity(0.38) }
        return Theme.accent
    }

    private func toggleSelection(index: Int) {
        if selectedBarIndex == index {
            selectedBarIndex = nil
        } else {
            selectedBarIndex = index
        }
    }

    private func moveSelection(by delta: Int, count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        if let current = selectedBarIndex {
            selectedBarIndex = min(max(current + delta, 0), count - 1)
        } else {
            selectedBarIndex = delta > 0 ? 0 : count - 1
        }
        return .handled
    }

    private func chartAccessibilitySummary(summary: HistorySummary) -> String {
        let totalSpoken = MetricsDurationFormatter.spokenDuration(seconds: summary.totalSeconds)
        return "Estimated listening history chart, \(summary.rangeLabel), total \(totalSpoken)"
    }

    private func statusChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.fieldRaised, in: RoundedRectangle(cornerRadius: 3))
    }
}
