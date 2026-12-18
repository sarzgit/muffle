import SwiftUI

/// Manage > Data tab: offline per-device opt-ins, pause/resume, and two-step confirmed clears.
struct MetricsSettingsView: View {
    let metrics: ListeningMetrics

    private enum PendingClear: Equatable {
        case history(deviceID: String, alias: String)
        case battery(deviceID: String, alias: String)

        var deviceID: String {
            switch self {
            case .history(let id, _), .battery(let id, _): return id
            }
        }

        var prompt: String {
            switch self {
            case .history(_, let alias):
                return "Clear listening history for \(alias)?"
            case .battery(_, let alias):
                return "Clear battery samples for \(alias)?"
            }
        }

        var confirmTitle: String {
            switch self {
            case .history: return "Clear History"
            case .battery: return "Clear Battery"
            }
        }
    }

    @State private var pendingClear: PendingClear?

    var body: some View {
        let _ = metrics.dataRevision
        let selectedDevice = metrics.activeDevice

        VStack(alignment: .leading, spacing: Theme.gap) {
            if let error = metrics.storageError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.warning)
                        .accessibilityHidden(true)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .field()
            }

            if let device = selectedDevice {
                deviceSelectorSection(device: device)
                historySection(device: device)
                batterySection(device: device)
            } else {
                emptyDevicesSection
            }

            if metrics.isSampleMode {
                HStack {
                    Spacer()
                    Button("Reset sample data") {
                        pendingClear = nil
                        metrics.resetSampleData()
                    }
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Theme.text)
        .onChange(of: metrics.selectedDeviceID) { _, newID in
            if let pending = pendingClear, pending.deviceID != newID {
                pendingClear = nil
            }
        }
    }

    // MARK: - Device Selector (Offline Safe, Stable Aliases Only)

    private func deviceSelectorSection(device: MetricsDeviceRecord) -> some View {
        let isConnected = metrics.isDeviceConnected(device.id)
        return VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack {
                Theme.label("Headset")
                Spacer()
                statusBadge(isConnected ? "Connected" : "Offline", color: isConnected ? Theme.accent : Theme.secondary)
            }

            if metrics.devices.count > 1 {
                HStack {
                    Text("Saved device")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("Saved device", selection: Binding(
                        get: { device.id },
                        set: { metrics.selectedDeviceID = $0 }
                    )) {
                        ForEach(metrics.devices) { item in
                            Text(item.alias).tag(item.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                .frame(minHeight: Theme.rowHeight)
            } else {
                Text(device.alias)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    private var emptyDevicesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Theme.label("Headset")
            Text("No saved headsets yet")
                .font(.system(size: 12, weight: .medium))
            Text("Connect your headphones once to manage local listening history and battery learning.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    // MARK: - Listening History Controls

    private func historySection(device: MetricsDeviceRecord) -> some View {
        let hasData = metrics.hasHistoryData(for: device.id)
        let confirmingHistory: Bool = {
            if case .history(let id, _) = pendingClear, id == device.id { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack(spacing: 6) {
                Theme.label("Listening history")
                Spacer()
                if !metrics.isHistorySupported {
                    statusBadge("Unavailable", color: Theme.warning)
                } else if device.historyEnabled && device.historyPaused {
                    statusBadge("Paused", color: Theme.warning)
                }
            }

            toggleRow(
                title: "Track on this Mac",
                isOn: Binding(
                    get: { device.historyEnabled },
                    set: { metrics.setHistoryEnabled($0, for: device.id) }
                ),
                disabled: !metrics.isHistorySupported
            )

            if metrics.isHistorySupported {
                Text("Estimates headphone output on this Mac. Calls and brief pauses can count. Only time totals stay on this Mac.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !metrics.isHistorySupported, let reason = metrics.historySupport.unavailableReason {
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if device.historyEnabled && metrics.isHistorySupported {
                    Button(device.historyPaused ? "Resume" : "Pause") {
                        metrics.setHistoryPaused(!device.historyPaused, for: device.id)
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Clear…") {
                    pendingClear = .history(deviceID: device.id, alias: device.alias)
                }
                .controlSize(.small)
                .disabled(!hasData)
            }

            if confirmingHistory, let confirm = pendingClear {
                confirmationBox(confirm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    // MARK: - Battery Forecast Controls

    private func batterySection(device: MetricsDeviceRecord) -> some View {
        let hasData = metrics.hasBatteryData(for: device.id)
        let evaluation = metrics.evaluateBattery(for: device.id)
        let confirmingBattery: Bool = {
            if case .battery(let id, _) = pendingClear, id == device.id { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: Theme.rowGap) {
            HStack(spacing: 6) {
                Theme.label("Battery forecast")
                Spacer()
                if device.batteryEnabled && device.batteryPaused {
                    statusBadge("Paused", color: Theme.warning)
                }
            }

            toggleRow(
                title: "Learn discharge rate",
                isOn: Binding(
                    get: { device.batteryEnabled },
                    set: { metrics.setBatteryEnabled($0, for: device.id) }
                ),
                disabled: false
            )

            if let detail = evaluation.detail, device.batteryEnabled {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if device.batteryEnabled {
                    Button(device.batteryPaused ? "Resume" : "Pause") {
                        metrics.setBatteryPaused(!device.batteryPaused, for: device.id)
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Clear…") {
                    pendingClear = .battery(deviceID: device.id, alias: device.alias)
                }
                .controlSize(.small)
                .disabled(!hasData)
            }

            if confirmingBattery, let confirm = pendingClear {
                confirmationBox(confirm)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .field()
    }

    // MARK: - Shared Controls

    private func toggleRow(title: String, isOn: Binding<Bool>, disabled: Bool) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.accent)
                .disabled(disabled)
        }
        .frame(minHeight: Theme.rowHeight)
    }

    private func confirmationBox(_ pending: PendingClear) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(pending.prompt)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Cancel") {
                    pendingClear = nil
                }
                .controlSize(.small)
                Spacer()
                Button(pending.confirmTitle, role: .destructive) {
                    switch pending {
                    case .history(let id, _):
                        metrics.clearHistory(for: id)
                    case .battery(let id, _):
                        metrics.clearBattery(for: id)
                    }
                    pendingClear = nil
                }
                .controlSize(.small)
                .foregroundStyle(Theme.critical)
            }
        }
        .padding(10)
        .background(Theme.ground, in: RoundedRectangle(cornerRadius: Theme.radius - 2))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radius - 2)
                .stroke(Theme.rule, lineWidth: 1)
        )
    }

    private func statusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.fieldRaised, in: RoundedRectangle(cornerRadius: 3))
    }
}
