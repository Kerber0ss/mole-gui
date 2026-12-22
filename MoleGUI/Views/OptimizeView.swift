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
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                content
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The apply handler and the localized failure messages read this
        // snapshot; refresh it whenever the language changes.
        .task(id: l10n.languageIdentifier) { optimize.setLocalization(l10n) }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch optimize.scanState {
        case .idle:
            Text(l10n.string("optimize.idle"))
                .foregroundStyle(.secondary)
            panel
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
                    EmptyStatePane(text: l10n.string("optimize.empty"), symbolName: "gauge")
                } else {
                    Text(l10n.string("optimize.unrecognized"))
                        .foregroundStyle(.secondary)
                }
            } else {
                taskSections(preview.tasks)
            }
            if !preview.summaryLines.isEmpty {
                summaryBlock(preview.summaryLines)
            }
            effectsNote
            cliOutputDisclosure(preview.stdoutText)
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

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.string("optimize.heading"))
                    .font(.title2.weight(.semibold))
                Spacer()
                if optimize.scanState == .scanning {
                    Button(l10n.string("operation.cancel")) {
                        optimize.cancel()
                    }
                    .controlSize(.small)
                } else {
                    // Disabled while an apply runs: the controller would
                    // ignore the load, and a silent no-op button is worse
                    // than an honest one.
                    Button(l10n.string("optimize.rescan")) {
                        Task { await optimize.load() }
                    }
                    .controlSize(.small)
                    .disabled(optimize.isApplyActive)
                }
            }
        }
    }

    private var cancelledPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "stop.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(l10n.string("optimize.cancelled"))
                .foregroundStyle(.secondary)
            Button(l10n.string("optimize.previewAgain")) {
                Task { await optimize.load() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private var failurePane: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.orange)
            Text(failureText(optimize.failure ?? .generic))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(l10n.string("operation.tryAgain")) {
                Task { await optimize.load() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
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
                .font(.subheadline.weight(.semibold))
            ForEach(notes.indices, id: \.self) { index in
                Text(notes[index])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func taskSections(_ tasks: [OptimizeTask]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(tasks.indices, id: \.self) { index in
                taskSection(tasks[index])
            }
        }
    }

    private func taskSection(_ task: OptimizeTask) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(task.name)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(task.lines.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(task.lines.indices, id: \.self) { index in
                let line = task.lines[index]
                let symbol = lineSymbol(line.kind)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: symbol.name)
                        .foregroundStyle(symbol.color)
                        .accessibilityHidden(true)
                    Text(line.text)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.leading, 6)
            }
        }
    }

    /// The icon and colour of a report line's kind.
    private func lineSymbol(_ kind: OptimizeLineKind) -> (name: String, color: Color) {
        switch kind {
        case .planned:
            ("circle", .secondary)
        case .success:
            ("checkmark.circle", .green)
        case .attention:
            ("exclamationmark.triangle", .orange)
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
                .font(.subheadline.weight(.semibold))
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

    // MARK: CLI output

    private func cliOutputDisclosure(_ text: String) -> some View {
        DisclosureGroup {
            Text(text.isEmpty ? " " : text)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(l10n.string("optimize.cliOutput"))
                .font(.subheadline)
        }
    }
}