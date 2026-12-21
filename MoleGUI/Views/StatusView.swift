import Charts
import SwiftUI

/// The Status section: a live connection banner, the selected metric cards,
/// time-based charts and the top processes. Reads the shared monitor and the
/// visible-metric setting; both the window and the menu bar share one stream.
struct StatusView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                connectionBanner
                content
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Connection

    @ViewBuilder
    private var connectionBanner: some View {
        let path = model.monitor.executablePath
        HStack(spacing: 8) {
            switch model.monitor.connection {
            case .streaming:
                Circle().fill(.green).frame(width: 8, height: 8)
                Text(l10n.string("status.live"))
            case .connecting:
                ProgressView().controlSize(.small)
                Text(l10n.string("status.connecting"))
            case .reconnecting(let detail):
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(l10n.string("status.reconnecting"))
                if !detail.isEmpty { detailText(detail) }
            case .failed(let detail):
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(l10n.string("status.failed"))
                if !detail.isEmpty { detailText(detail) }
            case .stopped:
                Image(systemName: "stop.circle")
                Text(l10n.string("status.stopped"))
            case .idle:
                Image(systemName: "minus.circle")
                Text(path == nil ? l10n.string("probe.unavailable") : l10n.string("status.idle"))
            }
            Spacer()
            if let error = model.monitor.lastError, case .streaming = model.monitor.connection {
                detailText(error)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func detailText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .textSelection(.enabled)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if model.monitor.executablePath == nil {
            EmptyStatePane(text: l10n.string("probe.unavailable"),
                           symbolName: "exclamationmark.triangle")
        } else if let snapshot = model.monitor.latest {
            metricCards(snapshot)
            charts
            processesSection(snapshot)
        } else {
            VStack(spacing: 8) {
                ProgressView()
                Text(l10n.string("status.waiting"))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        }
    }

    private func visible(_ metric: StatusMetric) -> Bool {
        model.settings.visibleMetrics.contains(metric)
    }

    // MARK: Metric cards

    @ViewBuilder
    private func metricCards(_ s: StatusSnapshot) -> some View {
        let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]
        LazyVGrid(columns: columns, spacing: 10) {
            if visible(.cpu) {
                MetricCard(title: l10n.string("metric.cpu"), symbol: "cpu",
                           value: oneDecimal(s.cpu.usagePercent) + "%",
                           subtitle: String(format: l10n.string("metric.cpu.load"),
                                            s.cpu.load1, s.cpu.load5, s.cpu.load15))
            }
            if visible(.memory) {
                MetricCard(title: l10n.string("metric.memory"), symbol: "memorychip",
                           value: zeroDecimal(s.memory.usedPercent) + "%",
                           subtitle: l10n.string("metric.memory.used",
                                                 [bytes(s.memory.usedBytes), bytes(s.memory.totalBytes)]))
            }
            if visible(.swap) {
                swapCard(s)
            }
            if visible(.disk), let disk = s.disks.first {
                MetricCard(title: disk.mount, symbol: "internaldrive",
                           value: zeroDecimal(disk.usedPercent) + "%",
                           subtitle: l10n.string("metric.disk.used",
                                                 [bytes(disk.usedBytes), bytes(disk.totalBytes)])
                    + (disk.isExternal ? " · " + l10n.string("metric.disk.external") : ""))
            }
            if visible(.network) {
                MetricCard(title: l10n.string("metric.network"), symbol: "network",
                           value: String(format: "%.1f", totalRx(s)) + " / "
                                + String(format: "%.1f", totalTx(s)) + " MB/s",
                           subtitle: l10n.string("metric.network.subtitle"))
            }
            if visible(.battery), let battery = s.battery {
                MetricCard(title: l10n.string("metric.battery"), symbol: "battery.75percent",
                           value: "\(battery.percent)%",
                           subtitle: batterySubtitle(battery))
            }
            if visible(.processes) {
                MetricCard(title: l10n.string("metric.processes"), symbol: "list.bullet",
                           value: "\(s.processCount)",
                           subtitle: l10n.string("metric.processes.subtitle"))
            }
            if visible(.temperatures), let thermal = s.temperatures {
                MetricCard(title: l10n.string("metric.temperatures"), symbol: "thermometer.medium",
                           value: temperatureValue(thermal),
                           subtitle: temperatureSubtitle(thermal))
            }
        }
    }

    @ViewBuilder
    private func swapCard(_ s: StatusSnapshot) -> some View {
        if s.memory.swapTotalBytes > 0 {
            let used = Double(s.memory.swapUsedBytes)
            let total = Double(s.memory.swapTotalBytes)
            MetricCard(title: l10n.string("metric.swap"), symbol: "arrow.left.arrow.right",
                       value: zeroDecimal(used / total * 100) + "%",
                       subtitle: l10n.string("metric.swap.used",
                                             [bytes(s.memory.swapUsedBytes), bytes(s.memory.swapTotalBytes)]))
        } else {
            MetricCard(title: l10n.string("metric.swap"), symbol: "arrow.left.arrow.right",
                       value: "—",
                       subtitle: l10n.string("metric.swap.none"))
        }
    }

    private func batterySubtitle(_ battery: BatterySample) -> String {
        var parts = [batteryStatusText(battery.status)]
        if let timeLeft = battery.timeLeft, !timeLeft.isEmpty {
            parts.append(l10n.string("metric.battery.timeLeft", [timeLeft]))
        }
        if let health = battery.health, !health.isEmpty {
            parts.append(batteryHealthText(health))
        }
        return parts.joined(separator: " · ")
    }

    /// Mole reports battery status as a raw string; the known values are
    /// localized and anything unknown passes through unchanged.
    private func batteryStatusText(_ status: String) -> String {
        switch status.lowercased() {
        case "charging":
            return l10n.string("battery.status.charging")
        case "discharging":
            return l10n.string("battery.status.discharging")
        case "ac power":
            return l10n.string("battery.status.acPower")
        default:
            return status
        }
    }

    /// Mole reports battery health as a raw string; the known value is
    /// localized and anything unknown passes through unchanged.
    private func batteryHealthText(_ health: String) -> String {
        switch health.lowercased() {
        case "good":
            return l10n.string("battery.health.good")
        default:
            return health
        }
    }

    private func temperatureValue(_ t: TemperatureSample) -> String {
        if let cpu = t.cpuTemp { return String(format: "%.0f°C", cpu) }
        if let gpu = t.gpuTemp { return String(format: "%.0f°C", gpu) }
        if let battery = t.batteryTemp { return String(format: "%.0f°C", battery) }
        return "—"
    }

    private func temperatureSubtitle(_ t: TemperatureSample) -> String {
        var parts: [String] = []
        if let cpu = t.cpuTemp { parts.append(l10n.string("metric.temp.cpu", [String(format: "%.0f", cpu)])) }
        if let gpu = t.gpuTemp { parts.append(l10n.string("metric.temp.gpu", [String(format: "%.0f", gpu)])) }
        if let battery = t.batteryTemp { parts.append(l10n.string("metric.temp.battery", [String(format: "%.0f", battery)])) }
        if let fans = t.fanCount, fans > 0, let speed = t.fanSpeed {
            parts.append(l10n.string("metric.temp.fan", [String(speed)]))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Charts

    @ViewBuilder
    private var charts: some View {
        let history = model.monitor.history
        if history.count > 1 {
            VStack(alignment: .leading, spacing: 14) {
                if visible(.cpu) {
                    chartBlock(title: l10n.string("chart.cpu"), history: history) {
                        $0.snapshot.cpu.usagePercent
                    }
                }
                if visible(.memory) || visible(.swap) {
                    chartBlock(title: l10n.string("chart.memory"), history: history) {
                        $0.snapshot.memory.usedPercent
                    }
                }
                if visible(.network) {
                    chartBlock(title: l10n.string("chart.network"), history: history) {
                        totalRx($0.snapshot) + totalTx($0.snapshot)
                    }
                }
            }
        }
    }

    private func chartBlock<Value: Plottable>(
        title: String,
        history: [StatusSample],
        value: @escaping (StatusSample) -> Value
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Chart(history) { sample in
                LineMark(x: .value("Time", sample.date), y: .value(title, value(sample)))
                    .interpolationMethod(.monotone)
            }
            .chartYAxis { AxisMarks(position: .leading) }
            .frame(height: 90)
        }
    }

    // MARK: Processes

    @ViewBuilder
    private func processesSection(_ s: StatusSnapshot) -> some View {
        if visible(.processes) && !s.topProcesses.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.string("processes.title"))
                    .font(.subheadline.weight(.semibold))
                ForEach(s.topProcesses, id: \.pid) { process in
                    HStack {
                        Text(process.name)
                            .lineLimit(1)
                        Spacer()
                        Text(String(format: "%.0f%%", process.cpuPercent))
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                        Text(bytes(process.memoryBytes))
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .trailing)
                    }
                    .font(.caption)
                }
            }
        }
    }

    // MARK: Formatting

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func zeroDecimal(_ value: Double) -> String {
        String(format: "%.0f", value)
    }

    private func oneDecimal(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private func totalRx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.rxRateMbs }
    }

    private func totalTx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.txRateMbs }
    }
}

/// A compact card showing one current metric value.
struct MetricCard: View {
    let title: String
    let symbol: String
    let value: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}