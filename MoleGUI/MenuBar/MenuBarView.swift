import AppKit
import SwiftUI

/// The menu-bar icon. Shows a compact live CPU figure once the monitor streams,
/// and stays a plain symbol while connecting or idle. Rendered for the whole
/// app lifetime, so it also kicks off the shared monitor via `begin()`.
struct MenuBarLabel: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "sparkles")
            if let cpu = model.monitor.latest?.cpu.usagePercent {
                Text(String(format: "%.0f%%", cpu))
                    .font(.caption.monospacedDigit())
            }
        }
        .task { model.begin() }
    }
}

/// The menu-bar panel: live metrics, a preview-only quick clean scan, navigation
/// into the main window, and Dock / login / quit controls. Works with the main
/// window closed because `MenuBarExtra` is a scene that outlives the window.
struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            metricsList
            Divider()
            quickScanSection
            Divider()
            actionButtons
            Divider()
            loginSection
        }
        .padding(12)
        .frame(width: 320)
        .task { model.begin() }
        .onAppear { model.loginItem.refresh() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Mole GUI")
                .font(.headline)
            Spacer()
            connectionDot
        }
    }

    @ViewBuilder
    private var connectionDot: some View {
        switch model.monitor.connection {
        case .streaming:
            Circle().fill(.green).frame(width: 8, height: 8)
                .accessibilityLabel(l10n.string("status.live"))
        case .connecting:
            ProgressView().controlSize(.small)
        case .reconnecting, .failed:
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .stopped, .idle:
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Metrics

    @ViewBuilder
    private var metricsList: some View {
        if let s = model.monitor.latest {
            VStack(alignment: .leading, spacing: 4) {
                if model.settings.visibleMetrics.contains(.cpu) {
                    metricRow("cpu", l10n.string("metric.cpu"),
                              String(format: "%.1f%%", s.cpu.usagePercent))
                }
                if model.settings.visibleMetrics.contains(.memory) {
                    metricRow("memorychip", l10n.string("metric.memory"),
                              String(format: "%.0f%%", s.memory.usedPercent))
                }
                if model.settings.visibleMetrics.contains(.swap), s.memory.swapTotalBytes > 0 {
                    metricRow("arrow.left.arrow.right", l10n.string("metric.swap"),
                              bytes(s.memory.swapUsedBytes) + " / " + bytes(s.memory.swapTotalBytes))
                }
                if model.settings.visibleMetrics.contains(.disk), let disk = s.disks.first {
                    metricRow("internaldrive", disk.mount,
                              String(format: "%.0f%%", disk.usedPercent))
                }
                if model.settings.visibleMetrics.contains(.network) {
                    metricRow("network", l10n.string("metric.network"),
                              String(format: "%.1f / %.1f MB/s", totalRx(s), totalTx(s)))
                }
                if model.settings.visibleMetrics.contains(.battery), let battery = s.battery {
                    metricRow("battery.75percent", l10n.string("metric.battery"), "\(battery.percent)%")
                }
                if model.settings.visibleMetrics.contains(.processes) {
                    metricRow("list.bullet", l10n.string("metric.processes"), "\(s.processCount)")
                }
                if model.settings.visibleMetrics.contains(.temperatures), let t = s.temperatures {
                    metricRow("thermometer.medium", l10n.string("metric.temperatures"), menuTemps(t))
                }
            }
        } else {
            Text(l10n.string("status.waiting"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func metricRow(_ symbol: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .monospacedDigit()
        }
        .font(.caption)
    }

    private func menuTemps(_ t: TemperatureSample) -> String {
        var parts: [String] = []
        if let cpu = t.cpuTemp { parts.append(String(format: "%.0f°", cpu)) }
        if let gpu = t.gpuTemp { parts.append(String(format: "%.0f°", gpu)) }
        if let battery = t.batteryTemp { parts.append(String(format: "%.0f°", battery)) }
        return parts.isEmpty ? "—" : parts.joined(separator: " ")
    }

    // MARK: Quick scan

    @ViewBuilder
    private var quickScanSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch (model.quickScan.isRunning, model.quickScan.result, model.quickScan.failure) {
            case (true, _, _):
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(l10n.string("menu.quickScanRunning"))
                        .font(.caption)
                    Spacer()
                    Button(l10n.string("operation.cancel")) {
                        model.quickScan.cancel()
                    }
                    .controlSize(.small)
                }
            case (false, let result?, _):
                Text(l10n.string("menu.quickScan"))
                    .font(.caption.weight(.semibold))
                ScrollView {
                    Text(result.text.isEmpty ? l10n.string("operation.emptyPreview") : result.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                Text(l10n.string("menu.quickScanNote"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(l10n.string("menu.quickScanAgain")) { model.quickScan.run() }
                        .controlSize(.small)
                    Spacer()
                    Button(l10n.string("menu.quickScanClose")) { model.quickScan.reset() }
                        .controlSize(.small)
                }
            case (false, nil, let failure?):
                Label(failureText(failure), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Button(l10n.string("menu.quickScan")) { model.quickScan.run() }
                    .controlSize(.small)
            default:
                Button(l10n.string("menu.quickScan")) {
                    model.quickScan.run()
                }
                .controlSize(.small)
                Text(l10n.string("menu.quickScanHint"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func failureText(_ failure: QuickScanFailure) -> String {
        switch failure {
        case .unavailable: return l10n.string("quickscan.unavailable")
        case .timedOut: return l10n.string("quickscan.timedOut")
        case .failed(let detail):
            return detail.isEmpty ? l10n.string("quickscan.failed")
                : l10n.string("quickscan.failed", [detail])
        case .launch(let detail): return l10n.string("quickscan.launch", [detail])
        case .generic: return l10n.string("quickscan.generic")
        }
    }

    // MARK: Actions

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(l10n.string("menu.openGUI")) { openSection(.status) }
            Button(l10n.string("menu.diskMap")) { openSection(.analyze) }
            Button(l10n.string("sidebar.settings")) { openSection(.settings) }
            Toggle(isOn: Binding(get: { model.settings.showInDock },
                                 set: { model.settings.showInDock = $0 })) {
                Text(l10n.string("settings.showInDock"))
            }
            .toggleStyle(.checkbox)
            Button(l10n.string("menu.quit")) { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openSection(_ item: SidebarItem) {
        model.selection = item
        openWindow(id: "main")
        NSApp.activate()
    }

    // MARK: Login item

    private var loginSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { model.loginItem.isEnabled },
                                 set: { model.loginItem.setEnabled($0) })) {
                Text(l10n.string("menu.launchAtLogin"))
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            if let loginError = model.loginItem.errorMessage {
                Text(loginError)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Text(l10n.string("menu.launchAtLoginNote"))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Formatting

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func totalRx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.rxRateMbs }
    }

    private func totalTx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.txRateMbs }
    }
}