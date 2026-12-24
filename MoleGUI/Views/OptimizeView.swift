import SwiftUI

/// The Optimize section: `mo optimize --dry-run` recommendations and the
/// confirmed apply of the whole task set, with an honest picture of what a
/// run actually did.
///
/// Dry-run preview is the only automatic behaviour and changes nothing.
/// Applying requires an explicit confirmation and runs the CLI's whole task
/// set in one operation — individual tasks cannot be selected. Some tasks
/// need administrator rights: Mole asks for the password itself through its
/// own dialog, and the sudo-requiring tasks are skipped when it is refused;
/// the GUI never runs sudo. Caches and indexes may be rebuilt, and cancelling
/// does not roll back tasks already done. The per-task applied/unchanged
/// split in the report is a heuristic over the CLI's text; the CLI's own
/// summary is shown separately. The CLI's raw stdout stays available as
/// diagnostics.
struct OptimizeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    private var optimize: OptimizeModel { model.optimize }

    var body: some View {
        // The detail pane pushes a task's lines in the same window (HIG:
        // "don't open new windows by default"); the system back button and the
        // window title follow the stack.
        NavigationStack(path: drillBinding) {
            rootPane
                .navigationDestination(for: OptimizeDrill.self) { target in
                    drilledPane(target)
                }
        }
    }

    private var rootPane: some View {
        // The idle, cancelled and failed panes are centered blocks (§8): they
        // fill the pane directly instead of riding the scroll view, which
        // pins its content to the top edge.
        Group {
            if optimize.scanState == .scanning || optimize.scanState == .ready {
                scrollHost
            } else {
                content
            }
        }
        // Scan-state panes cross-fade (.smooth; instant under Reduce Motion).
        .smoothPhaseChange(for: optimize.scanState)
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        // HIG §1: one title above the whole split view — the pane owns it and
        // pushed panes override it with the nested list's name (§5).
        .navigationTitle(SidebarItem.optimize.title(model.l10n))
        .toolbar { sectionToolbar }
        // The apply handler and the localized failure messages read this
        // snapshot; refresh it whenever the language changes.
        .task(id: l10n.languageIdentifier) { optimize.setLocalization(l10n) }
    }

    private var scrollHost: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The stack path binding: the app-lifetime holder owns the path so a push
    /// survives model ticks and section switches; the setter keeps the id
    /// trail in step for the row highlight.
    private var drillBinding: Binding<NavigationPath> {
        Binding(get: { model.optimizeDrill.path },
                set: { newValue in
                    model.optimizeDrill.path = newValue
                    model.optimizeDrill.idTrail = Array(model.optimizeDrill.idTrail
                        .prefix(newValue.count))
                })
    }

    private func push(_ id: String, _ target: OptimizeDrill) {
        model.optimizeDrill.path.append(target)
        model.optimizeDrill.idTrail.append(id)
    }

    // MARK: Toolbar

    /// The section action as a toolbar SF Symbol, mirrored by a menu command
    /// (`MoleCommands`); `.help` is the icon button's tooltip (§6.1). Round-2
    /// decision (coordinator): the system glass chip — see the Clean toolbar
    /// comment. While the scan runs the slot offers cancelling instead; the
    /// rescan is disabled while an apply runs — the controller would ignore
    /// the load, and a silent no-op button is worse than an honest one.
    @ToolbarContentBuilder
    private var sectionToolbar: some ToolbarContent {
        ToolbarItem {
            if optimize.scanState == .scanning {
                let cancelLabel = l10n.string("operation.cancel")
                Button(cancelLabel, systemImage: "xmark.circle") {
                    optimize.cancel()
                }
                .help(cancelLabel)
            } else {
                let rescanLabel = l10n.string("optimize.rescan")
                Button(rescanLabel, systemImage: "arrow.clockwise") {
                    Task { await optimize.load() }
                }
                .help(rescanLabel)
                .disabled(optimize.isApplyActive)
            }
        }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch optimize.scanState {
        case .idle:
            // §8: the standard ContentUnavailableView form — symbol, title,
            // one secondary line, the section's single prominent capsule
            // action inside the component.
            EmptyStatePane(symbolName: "gauge",
                           title: l10n.string("optimize.emptyTitle"),
                           description: l10n.string("optimize.idle"),
                           actionLabel: l10n.string("optimize.previewAgain")) {
                Task { await optimize.load() }
            }
        case .scanning:
            // The panel's own loading row covers the workflow side.
            panel
        case .cancelled:
            cancelledPane
        case .failed:
            failurePane
        case .ready:
            readyContent
        }
    }

    private var panel: some View {
        OperationPanel(controller: optimize.controller,
                       showsPreviewItems: false,
                       confirmNote: l10n.string("optimize.confirmNote"))
    }

    @ViewBuilder
    private var readyContent: some View {
        if let preview = optimize.preview {
            if !preview.notes.isEmpty {
                diagnosticsBlock(preview.notes)
            }
            if preview.tasks.isEmpty {
                // An empty stdout is genuinely nothing to optimize; output
                // the parser did not recognize is shown as such, with the
                // raw text below — never as a fact about the machine.
                if preview.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    EmptyStatePane(symbolName: "gauge",
                                   title: l10n.string("optimize.emptyTitle"),
                                   description: l10n.string("optimize.empty"),
                                   actionLabel: l10n.string("optimize.previewAgain")) {
                        Task { await optimize.load() }
                    }
                } else {
                    Text(l10n.string("optimize.unrecognized"))
                        .foregroundStyle(.secondary)
                }
            } else {
                taskRows(preview.tasks)
            }
            if !preview.summaryLines.isEmpty {
                summaryBlock(preview.summaryLines)
            }
            effectsNote
            panel
            // The exit-status/stderr notice of the last apply with a parsed
            // report: a separate notice, not another failure.
            if let notice = optimize.applyNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var cancelledPane: some View {
        // The system ContentUnavailableView with the next-step button inside
        // the component (macos-components.md §8, §12.6).
        ContentUnavailableView {
            Label(l10n.string("optimize.cancelled"), systemImage: "stop.circle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            // The preview already ran once and was cancelled: the next step
            // retries it, not launches it (§8).
            Button(l10n.string("operation.retryPreview")) {
                Task { await optimize.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var failurePane: some View {
        ContentUnavailableView {
            Label(failureText(optimize.failure ?? .generic),
                  systemImage: "exclamationmark.triangle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            // The preview already ran once and failed: retry it (§8).
            Button(l10n.string("operation.retryPreview")) {
                Task { await optimize.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failureText(_ failure: OptimizeFailure) -> String {
        switch failure {
        case .unavailable:
            l10n.string("optimize.error.unavailable")
        case .timedOut:
            l10n.string("optimize.error.timedOut")
        case .failed(let detail):
            l10n.string("optimize.error.failed", [detail])
        case .launch(let detail):
            l10n.string("optimize.error.launch", [detail])
        case .generic:
            l10n.string("optimize.error.generic")
        }
    }

    // MARK: Notes, tasks and summary

    /// The CLI's own diagnostics block: system health, memory pressure and
    /// the performance diagnosis, kept as printed.
    private func diagnosticsBlock(_ notes: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l10n.string("optimize.diagnostics"))
                .font(.headline)
            ForEach(notes.indices, id: \.self) { index in
                Text(notes[index])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    /// The root list: one System-Settings-style row per task (the task name,
    /// its line count, a chevron) plus the CLI's raw stdout as a row. Tapping
    /// pushes the nested pane in the same window — an accordion of tasks in
    /// one flow would break the one-disclosure rule (macos-components.md
    /// §6.3).
    private func taskRows(_ tasks: [OptimizeTask]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(tasks.indices, id: \.self) { index in
                let task = tasks[index]
                let id = "task:\(task.name)"
                // The row carries the localized task name: the CLI reports
                // its tasks in English (hig42-design typography §1.3).
                DrillRowView(id: id,
                             name: OptimizeModel.displayName(task.name, l10n: l10n),
                             symbolName: taskSymbol(task.name),
                             meta: "\(task.lines.count)",
                             active: model.optimizeDrill.idTrail.last == id) {
                    push(id, .task(task.name))
                }
            }
            DrillRowView(id: "cli", name: l10n.string("optimize.cliOutput"),
                         symbolName: "terminal",
                         active: model.optimizeDrill.idTrail.last == "cli") {
                push("cli", .cliOutput)
            }
        }
    }

    /// A monochrome symbol for an optimize task: the icon covers what the
    /// task acts on (hig42-design §10). An unknown task gets the wrench.
    private func taskSymbol(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("cache") { return "archivebox" }
        if lower.contains("index") { return "text.book.closed" }
        if lower.contains("log") { return "doc.text" }
        if lower.contains("mail") { return "envelope" }
        if lower.contains("trash") { return "trash" }
        if lower.contains("font") { return "textformat" }
        return "wrench.and.screwdriver"
    }

    /// One pushed pane: a task's report lines or the CLI's raw stdout. The
    /// window title follows the pane (HIG §5); the system back button pops it.
    @ViewBuilder
    private func drilledPane(_ target: OptimizeDrill) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                switch target {
                case .task(let name):
                    if let task = optimize.preview?.tasks.first(where: { $0.name == name }) {
                        taskLinesBody(task)
                    }
                case .cliOutput:
                    cliOutputBody(optimize.preview?.stdoutText ?? "")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        .navigationTitle(drilledTitle(target))
    }

    private func drilledTitle(_ target: OptimizeDrill) -> String {
        switch target {
        case .task(let name):
            // The pushed pane's title is the task's own name — localized like
            // the row that pushed it (HIG §5: the title matches the pane).
            return OptimizeModel.displayName(name, l10n: l10n)
        case .cliOutput:
            return l10n.string("optimize.cliOutput")
        }
    }

    /// One pushed pane's report lines, in the shared row anatomy: a Headline
    /// header over a grouped card whose rows carry the status symbol, the
    /// line's text at Body, its kind as trailing secondary meta, the dividers
    /// inside the card and the 28pt hit minimum (macos-components.md §6.1,
    /// §6.3; the same anatomy as the Clean drill rows and the whitelist
    /// editor). A checkbox would lie here: the CLI has no per-task selection,
    /// so the row carries no toggle — deliberate deviation, stated in the
    /// round report.
    private func taskLinesBody(_ task: OptimizeTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.string("optimize.reportLines"))
                    .font(.headline)
                Spacer()
            }
            VStack(spacing: 0) {
                ForEach(task.lines.indices, id: \.self) { index in
                    let line = task.lines[index]
                    let symbol = lineSymbol(line.kind)
                    if index > 0 {
                        Divider().padding(.leading, 10)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol.name)
                            .foregroundStyle(symbol.color)
                            .frame(width: 16, alignment: .center)
                            .accessibilityHidden(true)
                        Text(line.text)
                            .font(.body)
                            .textSelection(.enabled)
                        Spacer(minLength: 8)
                        Text(lineKindName(line.kind))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                }
            }
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    /// The trailing meta of a report line: its kind in words, so the symbol's
    /// colour is never the only carrier (hig42-design charts-live-data §4.1).
    private func lineKindName(_ kind: OptimizeLineKind) -> String {
        switch kind {
        case .planned:
            return l10n.string("optimize.kind.planned")
        case .success:
            return l10n.string("optimize.kind.success")
        case .attention:
            return l10n.string("optimize.kind.attention")
        case .unavailable:
            return l10n.string("optimize.kind.unavailable")
        case .failed:
            return l10n.string("optimize.kind.failed")
        case .info:
            return l10n.string("optimize.kind.info")
        }
    }

    private func cliOutputBody(_ text: String) -> some View {
        Text(text.isEmpty ? " " : text)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The icon and colour of a report line's kind.
    private func lineSymbol(_ kind: OptimizeLineKind) -> (name: String, color: Color) {
        switch kind {
        case .planned:
            ("circle", .secondary)
        case .success:
            ("checkmark.circle", Color.statusSuccess)
        case .attention:
            ("exclamationmark.triangle", Color.warningText)
        case .unavailable:
            ("minus.circle", .secondary)
        case .failed:
            ("xmark.circle", .red)
        case .info:
            ("info.circle", .secondary)
        }
    }

    /// The CLI's own summary block, shown separately from the report: the
    /// per-task applied/unchanged split in the report is a heuristic over the
    /// CLI's text, the summary is its authoritative count.
    private func summaryBlock(_ summaryLines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l10n.string("optimize.summary"))
                .font(.headline)
            ForEach(summaryLines.indices, id: \.self) { index in
                Text(summaryLines[index])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Text(l10n.string("optimize.summaryHeuristicNote"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// The consequences and the rights the apply needs, always visible next
    /// to the operation controls.
    private var effectsNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(l10n.string("optimize.effectsNote"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A pushed pane in the Optimize detail stack (HIG: drill-down in the same
/// window). The values are the task's own name, so a stale preview shows an
/// empty pane instead of crashing.
enum OptimizeDrill: Hashable {
    case task(String)
    case cliOutput
}