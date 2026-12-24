import AppKit
import ApplicationServices
import SwiftUI

/// The menu-bar icon. Shows a compact live CPU figure once the monitor streams,
/// and stays a plain symbol while connecting or idle. Rendered for the whole
/// app lifetime, so it also kicks off the shared monitor via `begin()`.
struct MenuBarLabel: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "sparkles")
                // A MenuBarExtra's title does not reliably become the status
                // item's accessibility name; set it explicitly
                // (hig42-design accessibility.md §8).
                .accessibilityLabel(model.l10n.string("menu.openGUI"))
            if let cpu = model.monitor.latest?.cpu.usagePercent {
                Text(String(format: "%.0f%%", cpu))
                    .font(.caption.monospacedDigit())
            }
        }
        .task { model.begin() }
    }
}

/// The menu-bar panel: live metrics and navigation into the main window, plus
/// quit. The quick scan, the disk map and the Dock / login toggles live in the
/// Settings pane (round-7 R7-3: everything the panel carried that Settings
/// already covers is gone from it). Works with the main window closed because
/// `MenuBarExtra` is a scene that outlives the window.
struct MenuBarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n

    /// The hover highlight of a menu-style action row (the Tailscale /
    /// CodexBar pattern: menu rows highlight under the pointer, never a
    /// stack of bordered buttons). `@StateObject`: the holder survives the
    /// monitor ticks that re-render the open panel, so the highlight does not
    /// drop while the pointer stays on the row (round-6 review M1).
    @StateObject private var menuHover = MenuRowHoverState()

    var body: some View {
        // The panel reads like a menu (hig42-design macos-components.md §3:
        // the window style only for information-dense monitoring panels,
        // which this is): header and status, key-value metrics without
        // cards, the menu-style navigation actions, and the quit row last
        // after a divider (§7: ⌘Q Quit).
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            metricsList
            Divider()
            actionMenu
            Divider()
            menuRow("quit", l10n.string("menu.quit"), symbol: "power") {
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
            // Breathing room under the last row (round-7 R7-2): the panel's
            // own 12pt padding plus this — the quit row never sits on the
            // panel's edge.
            .padding(.bottom, 4)
        }
        .padding(12)
        .frame(width: 320)
        // The panel's popover window carries the appearance setting itself:
        // a per-view preferredColorScheme does not reach a MenuBarExtra's
        // window, and NSApp.appearance would leak into the status-item label
        // (which must stay on the system appearance).
        .background(WindowAppearanceSync(appearance: model.settings.appearance))
        .task { model.begin() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Mole GUI")
                .font(.headline)
            Spacer()
            connectionState
        }
    }

    /// The connection state: a distinct shape plus its text — never colour
    /// alone (hig42-design charts-live-data.md §4, accessibility.md §8).
    @ViewBuilder
    private var connectionState: some View {
        HStack(spacing: 4) {
            switch model.monitor.connection {
            case .streaming:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color.statusSuccess)
                Text(l10n.string("status.live"))
            case .connecting:
                ProgressView().controlSize(.small)
                Text(l10n.string("status.connecting"))
            case .reconnecting:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                Text(l10n.string("status.reconnecting"))
            case .failed:
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(Color.warningText)
                Text(l10n.string("status.failed"))
            case .stopped:
                Image(systemName: "stop.circle")
                    .foregroundStyle(.secondary)
                Text(l10n.string("status.stopped"))
            case .idle:
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
                Text(model.monitor.executablePath == nil
                     ? l10n.string("probe.unavailable")
                     : l10n.string("status.idle"))
            }
        }
        .font(.caption2)
        // The connection state is the critical word of this panel: primary,
        // never secondary (hig42-design R2 review finding).
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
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
                    // The title names the metric and the mount path is meta —
                    // the StatusView disk card's pattern (R3/R5): «/» as a
                    // title tells the user nothing about what is measured.
                    metricRow("internaldrive", l10n.string("metric.disk"),
                              String(format: "%.0f%%", disk.usedPercent)
                                  + " · " + disk.mount)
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

    // MARK: Actions

    /// The navigation actions as menu rows: a full-width row that carries a
    /// leading symbol, highlights under the pointer and keeps the 28pt hit
    /// minimum (hig42-design macos-components.md §2 — menu items, and
    /// typography-layout §5.1 — the 28pt default hit area). Within the group
    /// every item carries an icon, the rule of §2.
    private var actionMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            menuRow("open", l10n.string("menu.openGUI"), symbol: "macwindow") {
                openSection(.status)
                // The action closes the panel: the window it just opened
                // takes the screen (round-7 R7-3).
                MenuBarPanelWindowHolder.shared.close(
                    itemTitle: l10n.string("menu.openGUI"))
            }
            menuRow("settings", l10n.string("sidebar.settings"), symbol: "gearshape") {
                openSection(.settings)
                MenuBarPanelWindowHolder.shared.close(
                    itemTitle: l10n.string("menu.openGUI"))
            }
        }
    }

    private func menuRow(_ id: String, _ title: String, symbol: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 8)
            // 8pt vertical padding: the row reads ≥32pt tall, inside the
            // 28–32pt band of a menu-style action row (round-7 R7-2).
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
            .background(menuHover.id == id
                        ? Color.primary.opacity(0.08)
                        : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            menuHover.id = inside ? id : (menuHover.id == id ? nil : menuHover.id)
        }
    }

    private func openSection(_ item: SidebarItem) {
        model.selection = item
        openWindow(id: "main")
        NSApp.activate()
        // The window-style panel hides itself once it resigns key, so the
        // window just opened has to take the key — otherwise the panel
        // hangs over it (round-7 R7-3). The window appears asynchronously,
        // hence the two beats.
        for delay in [0.2, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSApp.windows.first {
                    $0.isVisible && $0.canBecomeKey
                        && $0.frame.width > 400
                }?.makeKey()
            }
        }
    }

    // MARK: Formatting

    private func bytes(_ value: Int64) -> String {
        localizedByteCount(value)
    }

    private func totalRx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.rxRateMbs }
    }

    private func totalTx(_ s: StatusSnapshot) -> Double {
        s.network.reduce(0) { $0 + $1.txRateMbs }
    }
}

/// The hover highlight of a menu-style action row (view state lives in an
/// observable holder: the build resolves no `@State` macro).
private final class MenuRowHoverState: ObservableObject {
    @Published var id: String?
}

/// The menu-bar panel's dismiss handle: the label's recorder captures the
/// status item's button, and an action row clicks it. The system toggle is
/// the only dismiss that closes the panel while keeping the MenuBarExtra
/// scene's own presented state in sync — hiding the window directly leaves
/// the scene believing the panel is open, so the next status-item click is
/// consumed as a toggle-off (round-7 R7-3).
private final class MenuBarPanelWindowHolder {
    static let shared = MenuBarPanelWindowHolder()

    /// Close the panel the way the system does: click the status item. Its
    /// toggle closes the open panel and keeps the MenuBarExtra scene's
    /// presented state in sync — hiding the window directly leaves the
    /// scene believing the panel is open, so the next status-item click is
    /// consumed as a toggle-off (round-7 R7-3).
    func close(itemTitle: String) {
        if clickStatusItem(titled: itemTitle) {
            Self.note("close: clicked the status item")
            return
        }
        // Safety net when the item cannot be found: hide the panel window
        // directly, accepting the scene-state desync.
        Self.note("close: status item not found; hiding the window")
        NSApp.windows.first {
            $0.isVisible && abs($0.frame.width - 320) < 20
        }?.orderOut(nil)
    }

    private func clickStatusItem(titled: String) -> Bool {
        let system = AXUIElementCreateApplication(
            ProcessInfo.processInfo.processIdentifier)
        guard let item = findMenuBarItem(system, titled: titled),
              let frame = frame(of: item) else { return false }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                      mouseCursorPosition: point,
                                      mouseButton: .left) else { continue }
            event.post(tap: .cghidEventTap)
            usleep(120_000)
        }
        return true
    }

    private func findMenuBarItem(_ element: AXUIElement, titled: String,
                                 depth: Int = 0) -> AXUIElement? {
        guard depth < 6 else { return nil }
        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,
                                            kAXChildrenAttribute as CFString,
                                            &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement] else { return nil }
        for child in children {
            var roleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString,
                                          &roleValue)
            if (roleValue as? String) == "AXMenuBarItem" {
                for attribute in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    var value: CFTypeRef?
                    AXUIElementCopyAttributeValue(child, attribute as CFString,
                                                  &value)
                    if (value as? String) == titled { return child }
                }
            }
            if let nested = findMenuBarItem(child, titled: titled,
                                            depth: depth + 1) {
                return nested
            }
        }
        return nil
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,
                                            kAXPositionAttribute as CFString,
                                            &positionValue) == .success,
              AXUIElementCopyAttributeValue(element,
                                            kAXSizeAttribute as CFString,
                                            &sizeValue) == .success else {
            return nil
        }
        let position = positionValue! as! AXValue
        let size = sizeValue! as! AXValue
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        AXValueGetValue(position, .cgPoint, &point)
        AXValueGetValue(size, .cgSize, &dimensions)
        return CGRect(origin: point, size: dimensions)
    }

    /// First-occurrence stderr trace, gated by `MOLE_PANEL_DEBUG`.
    static func note(_ message: String) {
        guard ProcessInfo.processInfo.environment["MOLE_PANEL_DEBUG"] != nil
        else { return }
        guard noted.insert(message).0 else { return }
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private static var noted: Set<String> = []
}

/// Applies the app's appearance setting to the panel's own window. A
/// MenuBarExtra popover ignores a per-view `preferredColorScheme`, and
/// `NSApp.appearance` would also repaint the status-item label (which belongs
/// to the system menu bar), so the setting lands on the window alone — the
/// same source of truth as the main window's `preferredColorScheme`.
private struct WindowAppearanceSync: NSViewRepresentable {
    let appearance: AppAppearance

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ nsView: NSView, context: Context) {
        // The hosting view joins its window only after the update pass, and
        // the popover's first layout may restyle the window after that: set
        // the appearance now and once more a beat later so the setting wins
        // either order.
        let apply = { nsView.window?.appearance = Self.nsAppearance(appearance) }
        DispatchQueue.main.async { apply() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { apply() }
    }

    static func nsAppearance(_ appearance: AppAppearance) -> NSAppearance? {
        switch appearance {
        case .system:
            return nil
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        }
    }
}