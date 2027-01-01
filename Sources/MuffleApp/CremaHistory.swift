import MuffleLink
import SwiftUI

struct DisambiguatedDevice: Equatable, Identifiable {
    let id: String
    let title: String
}

/// Pure presentation state for CremaHistory, kept deterministic for tests and Blood UI state parity.
struct HistoryViewPresentation: Equatable {
    let devices: [DisambiguatedDevice]
    let selectedDeviceTitle: String?
    let paused: Bool
    let caption: String
    let totalRight: String?
    let primaryText: String
    let isSecondaryDuration: Bool
    let statusMessage: String?
    let statusIsWarning: Bool
    let batteryValue: String
    let batteryShowsBolt: Bool
    let batteryIsActive: Bool
    let batteryIsMonospaced: Bool
    let batterySubtitle: String
    let storageError: String?
    let chartAccessibilityLabel: String

    static func disambiguatedDevices(_ records: [MetricsDeviceRecord]) -> [DisambiguatedDevice] {
        // Reserve every saved name before numbering duplicates, including names
        // that already carry a numeric suffix. Never rename a stored device.
        var reserved = Set(records.map(\.alias))
        var nextSuffix: [String: Int] = [:]
        return records.map { item in
            var title = item.alias
            if var suffix = nextSuffix[item.alias] {
                repeat {
                    title = "\(item.alias) (\(suffix))"
                    suffix += 1
                } while !reserved.insert(title).inserted
                nextSuffix[item.alias] = suffix
            } else {
                nextSuffix[item.alias] = 2
            }
            return DisambiguatedDevice(id: item.id, title: title)
        }
    }

    @MainActor
    static func make(
        metrics: ListeningMetrics,
        period: HistoryPeriod,
        selectedBarIndex: Int?,
        hoveredBarIndex: Int?
    ) -> (summary: HistorySummary, presentation: HistoryViewPresentation) {
        let device = metrics.activeDevice
        let summary = metrics.historySummary(for: period, deviceID: device?.id)
        let chartLayout = BloodUIStateBridge.historyChartLayout(
            barSeconds: summary.bars.map(\.seconds),
            selectedIndex: selectedBarIndex,
            hoveredIndex: hoveredBarIndex
        )
        let activeIndex: Int? = if let chartLayout {
            chartLayout.activeIndex
        } else {
            selectedBarIndex.flatMap { (!summary.isEmpty && summary.bars.indices.contains($0)) ? $0 : nil }
                ?? hoveredBarIndex.flatMap { (!summary.isEmpty && summary.bars.indices.contains($0)) ? $0 : nil }
        }
        let inspectedBar: HistoryBarItem? = activeIndex.flatMap { summary.bars[$0] }

        let disambiguated = disambiguatedDevices(metrics.devices)
        let selectedTitle = device.flatMap { active in disambiguated.first(where: { $0.id == active.id })?.title }

        let caption: String
        let totalRight: String?
        if let bar = inspectedBar {
            caption = bar.detailLabel.uppercased()
            totalRight = "Total \(summary.formattedTotal)"
        } else {
            caption = summary.rangeLabel.uppercased()
            totalRight = nil
        }

        let primaryText: String
        if let bar = inspectedBar {
            if bar.seconds < 60.0 {
                primaryText = bar.seconds >= 1.0 ? "<1m" : "0m"
            } else {
                primaryText = MetricsDurationFormatter.shortDuration(seconds: bar.seconds, showZero: true)
            }
        } else if !metrics.isHistorySupported && summary.isEmpty {
            primaryText = "Unavailable"
        } else if device?.historyEnabled == false && summary.isEmpty {
            primaryText = "Tracking off"
        } else {
            primaryText = summary.formattedTotal
        }

        let statusMessage: String?
        if !metrics.isHistorySupported {
            statusMessage = metrics.historySupport.unavailableReason ?? "History unavailable on this macOS version."
        } else if let device {
            if !device.historyEnabled {
                statusMessage = summary.isEmpty ? "Enable in Manage > Data." : "Tracking off. Saved history remains visible."
            } else {
                statusMessage = nil
            }
        } else {
            statusMessage = "Connect a supported headset to start."
        }

        let evaluation = metrics.evaluateBattery(for: device?.id)
        let isConnected = device.map { metrics.isDeviceConnected($0.id) } ?? false
        let batteryValue: String
        let batteryShowsBolt: Bool
        let batteryIsActive: Bool
        let batteryIsMonospaced: Bool
        if device?.batteryEnabled != true {
            batteryValue = "Off"
            batteryShowsBolt = false
            batteryIsActive = false
            batteryIsMonospaced = false
        } else if let percent = evaluation.lastPercent {
            batteryValue = "\(percent)%"
            batteryShowsBolt = evaluation.isCharging && isConnected
            batteryIsActive = isConnected
            batteryIsMonospaced = true
        } else {
            batteryValue = isConnected ? "Reading" : "Offline"
            batteryShowsBolt = false
            batteryIsActive = false
            batteryIsMonospaced = true
        }

        let batterySubtitle: String
        if let detail = evaluation.detail {
            if let percent = evaluation.lastPercent {
                let prefix = "\(percent)% · "
                batterySubtitle = detail.hasPrefix(prefix) ? String(detail.dropFirst(prefix.count)) : detail
            } else {
                batterySubtitle = detail
            }
        } else if device?.batteryEnabled == false {
            batterySubtitle = "Enable learning in Manage > Data."
        } else {
            batterySubtitle = "Reconnect to refresh"
        }

        let totalSpoken = MetricsDurationFormatter.spokenDuration(seconds: summary.totalSeconds)
        let chartAccessibilityLabel = "Estimated listening history chart, \(summary.rangeLabel), total \(totalSpoken)"

        let presentation = HistoryViewPresentation(
            devices: disambiguated,
            selectedDeviceTitle: selectedTitle,
            paused: device?.historyPaused == true,
            caption: caption,
            totalRight: totalRight,
            primaryText: primaryText,
            isSecondaryDuration: summary.isEmpty && inspectedBar == nil,
            statusMessage: statusMessage,
            statusIsWarning: !metrics.isHistorySupported,
            batteryValue: batteryValue,
            batteryShowsBolt: batteryShowsBolt,
            batteryIsActive: batteryIsActive,
            batteryIsMonospaced: batteryIsMonospaced,
            batterySubtitle: batterySubtitle,
            storageError: metrics.storageError,
            chartAccessibilityLabel: chartAccessibilityLabel
        )
        return (summary, presentation)
    }
}

struct CremaHistory: View {
    let metrics: ListeningMetrics
    let revision: UInt64
    let onBack: () -> Void

    @Environment(\.panelTheme) private var theme
    @State private var period: HistoryPeriod = .week
    @State private var selectedBarIndex: Int?
    @State private var hoveredBarIndex: Int?
    @FocusState private var chartFocused: Bool

    init(controls: SceneController, revision: UInt64) {
        self.metrics = controls.metrics
        self.revision = revision
        self.onBack = { controls.showHistory = false }
    }

    init(metrics: ListeningMetrics, onBack: @escaping () -> Void) {
        self.metrics = metrics
        self.revision = metrics.dataRevision
        self.onBack = onBack
    }

    var body: some View {
        let _ = revision
        let p = theme.palette
        let (summary, viewState) = HistoryViewPresentation.make(
            metrics: metrics,
            period: period,
            selectedBarIndex: selectedBarIndex,
            hoveredBarIndex: hoveredBarIndex
        )
        let chartLayout = BloodUIStateBridge.historyChartLayout(
            barSeconds: summary.bars.map(\.seconds),
            selectedIndex: selectedBarIndex,
            hoveredIndex: hoveredBarIndex
        )
        let activeBarIndex: Int? = chartLayout?.activeIndex ?? {
            if let s = selectedBarIndex, !summary.isEmpty, summary.bars.indices.contains(s) { return s }
            if let h = hoveredBarIndex, !summary.isEmpty, summary.bars.indices.contains(h) { return h }
            return nil
        }()

        VStack(alignment: .leading, spacing: Theme.gap) {
            VStack(alignment: .leading, spacing: Theme.rowGap) {
                headerRow(viewState: viewState, p: p)
                periodSelector(p: p)
                readoutSection(viewState: viewState, p: p)
                if !summary.isEmpty {
                    barChart(summary: summary, activeBarIndex: activeBarIndex, viewState: viewState, p: p)
                }
                if let status = viewState.statusMessage {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(viewState.statusIsWarning ? Theme.warning : p.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .groupSurface(padding: Theme.gutter, cornerRadius: Theme.radius)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("Battery")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(p.text)
                    Spacer(minLength: 4)
                    if viewState.batteryShowsBolt {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(p.text)
                            .accessibilityLabel("Charging")
                    }
                    Text(viewState.batteryValue)
                        .font(viewState.batteryIsMonospaced
                              ? .system(size: 12, weight: .medium, design: .monospaced)
                              : .system(size: 12))
                        .foregroundStyle(viewState.batteryIsActive ? p.text : p.quiet)
                }
                Text(viewState.batterySubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(p.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .groupSurface(padding: Theme.gutter, cornerRadius: Theme.radius)

            if let error = viewState.storageError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: metrics.selectedDeviceID) { _, _ in
            selectedBarIndex = nil
            hoveredBarIndex = nil
        }
        .onChange(of: revision) { _, _ in
            let current = metrics.historySummary(for: period)
            if current.isEmpty {
                selectedBarIndex = nil
                hoveredBarIndex = nil
            } else {
                if let idx = selectedBarIndex, !current.bars.indices.contains(idx) { selectedBarIndex = nil }
                if let idx = hoveredBarIndex, !current.bars.indices.contains(idx) { hoveredBarIndex = nil }
            }
        }
    }

    @ViewBuilder
    private func headerRow(viewState: HistoryViewPresentation, p: PanelPalette) -> some View {
        HStack(spacing: 6) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Back")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(p.accent)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to controls")

            Spacer(minLength: 4)

            if viewState.devices.count > 1, let selectedTitle = viewState.selectedDeviceTitle {
                Menu {
                    ForEach(viewState.devices) { item in
                        Button {
                            metrics.selectedDeviceID = item.id
                        } label: {
                            if item.id == metrics.activeDevice?.id {
                                Label(item.title, systemImage: "checkmark")
                            } else {
                                Text(item.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(selectedTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(p.text)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Headset, \(selectedTitle)")
            } else {
                Text("Listening History")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.text)
                    .lineLimit(1)
            }

            if viewState.paused {
                Text("Paused")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.warning)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(p.bayRaised, in: RoundedRectangle(cornerRadius: 3))
            }
        }
        .frame(minHeight: 20)
    }

    private func periodSelector(p: PanelPalette) -> some View {
        HStack(spacing: 2) {
            ForEach(HistoryPeriod.allCases) { item in
                let selected = item == period
                Button {
                    guard period != item else { return }
                    period = item
                    selectedBarIndex = nil
                    hoveredBarIndex = nil
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? p.text : p.quiet)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .background(
                            selected ? p.bayRaised : Color.clear,
                            in: RoundedRectangle(cornerRadius: Theme.radius - 3, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.rawValue) history")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(p.ground, in: RoundedRectangle(cornerRadius: Theme.radius - 1, style: .continuous))
    }

    private func readoutSection(viewState: HistoryViewPresentation, p: PanelPalette) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(viewState.caption)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(p.quiet)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let totalRight = viewState.totalRight {
                    Text(totalRight)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(p.quiet)
                        .lineLimit(1)
                }
            }
            Text(viewState.primaryText)
                .font(.system(size: 24, weight: .medium, design: .monospaced))
                .foregroundStyle(viewState.isSecondaryDuration ? p.quiet : p.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .help("Estimated active output on this Mac, including calls and brief pauses.")
        }
    }

    private func barChart(
        summary: HistorySummary,
        activeBarIndex: Int?,
        viewState: HistoryViewPresentation,
        p: PanelPalette
    ) -> some View {
        let chartHeight: CGFloat = 94
        let bloodLayout = BloodUIStateBridge.historyChartLayout(
            barSeconds: summary.bars.map(\.seconds),
            selectedIndex: selectedBarIndex,
            hoveredIndex: hoveredBarIndex
        )
        let maxSec = bloodLayout?.maxSeconds ?? max(summary.bars.map(\.seconds).max() ?? 0, 1.0)
        let tickFontSize: CGFloat = summary.bars.count <= 5 ? 9 : 10

        return VStack(spacing: 5) {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(p.bayBorder)
                    .frame(height: 1)
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(Array(summary.bars.enumerated()), id: \.element.id) { index, bar in
                        let norm = (bloodLayout != nil && index < bloodLayout!.heights.count)
                            ? bloodLayout!.heights[index]
                            : (bar.seconds / maxSec)
                        let ratio = bar.seconds > 0 ? max(norm, 0.04) : 0
                        let barHeight = bar.seconds > 0 ? max(CGFloat(ratio) * (chartHeight - 4), 3) : 0
                        let highlighted = activeBarIndex == index
                        let dimmed = activeBarIndex != nil && activeBarIndex != index
                        let barColor: Color = {
                            if bar.seconds <= 0 { return .clear }
                            if highlighted { return p.text }
                            if dimmed { return p.accent.opacity(0.38) }
                            return p.accent
                        }()

                        Button {
                            selectedBarIndex = (selectedBarIndex == index) ? nil : index
                        } label: {
                            ZStack(alignment: .bottom) {
                                Color.clear
                                UnevenRoundedRectangle(
                                    topLeadingRadius: 3,
                                    bottomLeadingRadius: 0,
                                    bottomTrailingRadius: 0,
                                    topTrailingRadius: 3
                                )
                                .fill(barColor)
                                .frame(height: barHeight)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: chartHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in
                            if inside {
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
                    let highlighted = activeBarIndex == index
                    Text(bar.tickLabel)
                        .font(.system(size: tickFontSize, weight: .regular, design: .monospaced))
                        .foregroundStyle(highlighted ? p.text : p.quiet)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
        }
        .padding(3)
        .overlay {
            if chartFocused {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(p.accent.opacity(0.6), lineWidth: 1)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($chartFocused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .escape], phases: .down) { press in
            let count = summary.bars.count
            guard count > 0 else { return .ignored }
            switch press.key {
            case .leftArrow:
                if let cur = selectedBarIndex { selectedBarIndex = max(0, cur - 1) }
                else { selectedBarIndex = count - 1 }
                return .handled
            case .rightArrow:
                if let cur = selectedBarIndex { selectedBarIndex = min(count - 1, cur + 1) }
                else { selectedBarIndex = 0 }
                return .handled
            case .escape:
                if selectedBarIndex != nil {
                    selectedBarIndex = nil
                    return .handled
                }
                return .ignored
            default:
                return .ignored
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(viewState.chartAccessibilityLabel)
    }
}
