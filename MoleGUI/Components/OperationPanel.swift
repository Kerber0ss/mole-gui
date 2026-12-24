import Combine
import SwiftUI

/// Reusable interface for the shared operation workflow: dry-run preview,
/// explicit confirmation, progress, cancellation and the final report.
///
/// Applying is offered only when the caller supplied a real handler
/// (`OperationController.canApply`); dry-run preview is the default and the
/// confirmation step never applies anything by itself.
struct OperationPanel: View {
    @ObservedObject var controller: OperationController
    /// When false the panel skips its own item list: the host view draws a
    /// richer one (Clean groups items by category and marks the ones the
    /// interface will not apply). The heading, summary, confirmation,
    /// progress and report stay.
    var showsPreviewItems: Bool = true
    /// An extra warning shown inside the confirmation card (Clean: the
    /// irreversibility and scope; Optimize: the whole-task-set semantics).
    /// `nil` keeps the generic confirmation text alone.
    var confirmNote: String? = nil
    /// When non-nil the Apply button is unavailable and the panel shows this
    /// explanation instead (Clean: the release gate or a stale preview).
    /// `nil` keeps the ordinary enabled Apply button.
    var applyGate: String? = nil
    /// The confirmation card's first line: what the operation consists of
    /// (Apps: the app and its leftover files). `nil` keeps the generic
    /// confirmation message alone.
    var confirmComposition: String? = nil
    /// The confirmation step's primary label: the concrete verb of this
    /// operation (Apps: «Удалить и очистить X…»); `nil` keeps the generic
    /// «Apply».
    var confirmActionLabel: String? = nil
    /// The apply step's own verb: Clean deletes irreversibly («Удалить…»),
    /// the other sections keep the generic «Применить…». `nil` keeps the
    /// shared label.
    var applyActionLabel: String? = nil
    @Environment(\.l10n) private var l10n
    /// The item list's ordering (B2): name, byte size or modification date.
    /// `@StateObject` so the choice survives the pane's re-initializations
    /// and lives as long as this screen.
    @StateObject private var sortState = PreviewSortState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Phase swaps cross-fade with `.smooth` (never `.bouncy`) and go
            // instant under Reduce Motion (hig42-design macos-components.md
            // §9.2).
            phaseContent
                .smoothPhaseChange(for: controller.phase)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch controller.phase {
            case .idle:
                // The phase's primary action — the only prominent button
                // here — in the action row's anatomy: the trailing position
                // the confirm step's primary takes (hig42-design §6.1, §4.4).
                HStack {
                    Spacer()
                    Button(l10n.string("operation.preview")) {
                        Task { await controller.load() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            case .previewLoading:
                loadingRow(l10n.string("operation.loading"))
            case .previewReady(let preview):
                previewBody(preview)
                actionRow(showApply: controller.canApply)
            case .confirming(let preview):
                previewBody(preview)
                confirmationCard
            case .applying(let preview):
                previewBody(preview)
                progressBody
            case .cancelling:
                loadingRow(l10n.string("operation.cancelling"))
            case .cancelled(let report):
                reportBody(report)
                Text(l10n.string("operation.cancelNotice"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                finalRow(withReload: true)
            case .completed(let report):
                reportBody(report)
                finalRow(withReload: false)
            case .failed(let message):
                Label(l10n.string("operation.failedHeadline"),
                      systemImage: "exclamationmark.triangle")
                Text(message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button(l10n.string("operation.tryAgain")) {
                    Task { await controller.load() }
                }
            case .failedAfterChanges(let report, let message):
                Label(l10n.string("operation.failedHeadline"),
                      systemImage: "exclamationmark.triangle")
                Text(message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                reportBody(report)
                finalRow(withReload: false)
        }
    }

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel(text)
    }

    @ViewBuilder
    private func previewBody(_ preview: OperationPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(preview.heading)
                .font(.headline)
            if let summary = preview.summary {
                Text(summary)
                    .foregroundStyle(.secondary)
            }
            if !showsPreviewItems {
                // The host view lists the items itself (Clean: grouped by
                // category with per-item actions).
                EmptyView()
            } else if preview.items.isEmpty {
                Text(l10n.string("operation.emptyPreview"))
                    .foregroundStyle(.secondary)
            } else {
                // B2: the ordering of the deletion preview — by name, byte
                // size or modification date. The choice belongs to this
                // screen; the order is deterministic (ties fall back to the
                // name, unknown sizes and dates go last).
                if preview.items.count > 1 {
                    Picker(l10n.string("preview.sort"), selection: $sortState.mode) {
                        Text(l10n.string("preview.sort.name")).tag(PreviewSortMode.name)
                        Text(l10n.string("preview.sort.size")).tag(PreviewSortMode.size)
                        Text(l10n.string("preview.sort.date")).tag(PreviewSortMode.date)
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 180)
                }
                // The shared row anatomy (same as the Clean rows, minus the
                // checkbox and the shield): name with its detail underneath,
                // then the size. Lazy: a preview can hold many items.
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(sortedPreviewItems(preview.items, by: sortState.mode)) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.label)
                                    .font(.body)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let detail = item.detail {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                            }
                            Spacer(minLength: 8)
                            if let size = item.size {
                                Text(size)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actionRow(showApply: Bool) -> some View {
        HStack {
            Button(l10n.string("operation.reload")) {
                Task { await controller.load() }
            }
            if showApply {
                if let applyGate {
                    // The gate (a closed release gate, a stale preview) keeps
                    // the button unavailable and explains why; an unavailable
                    // primary action is not drawn prominent.
                    Button(applyActionLabel ?? l10n.string("operation.apply")) {
                        controller.requestConfirmation()
                    }
                    .disabled(true)
                    .help(applyGate)
                    Text(applyGate)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    // The phase's primary action: the only prominent button
                    // on the screen (HIG: one or two, and never in the
                    // toolbar as well).
                    Button(applyActionLabel ?? l10n.string("operation.apply")) {
                        controller.requestConfirmation()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var confirmationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // The composition first: what the operation consists of, before
            // the generic question (hig42-design §8: explain, don't blame).
            if let confirmComposition {
                Text(confirmComposition)
                    .font(.callout)
            }
            Text(l10n.string("operation.confirm.message"))
            if let confirmNote {
                Text(confirmNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            // The confirm pair sits at the trailing edge of the card, like a
            // system sheet's buttons: Cancel to the left of the primary, the
            // pair right (hig42-design §6.1: «button order puts confirm on the
            // right with Cancel to its left»; round-6 review I3).
            HStack {
                Spacer()
                Button(l10n.string("operation.confirm.cancel")) {
                    controller.cancelConfirmation()
                }
                .keyboardShortcut(.cancelAction)
                // No default keyboard shortcut: an ordinary Enter must never
                // confirm the applying action.
                Button(confirmActionLabel ?? l10n.string("operation.confirm.apply")) {
                    controller.applyConfirmed()
                }
                // The confirmation step's primary action — prominent in this
                // phase only, and naming the concrete operation.
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        // The shared content-card pattern: regular material, continuous
        // corners, 10–12pt radius band.
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var progressBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let progress = controller.progress {
                ProgressView(value: Double(progress.done),
                             total: Double(max(progress.total, 1)))
                    .accessibilityLabel(l10n.string("operation.progress.label"))
                Text(l10n.string("operation.progress", [progress.done, progress.total]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if let current = progress.current {
                    Text(current)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            Button(l10n.string("operation.cancel")) {
                controller.cancel()
            }
        }
    }

    @ViewBuilder
    private func reportBody(_ report: OperationReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            reportSection(l10n.string("operation.applied"), report.applied)
            if !report.skipped.isEmpty {
                reportSection(l10n.string("operation.skipped"), report.skipped)
            }
            if !report.failures.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.string("operation.failedItems"))
                        .font(.headline)
                    ForEach(report.failures.sorted(by: { $0.key < $1.key }), id: \.key) { entry in
                        Text("\(entry.key): \(entry.value)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func reportSection(_ title: String, _ labels: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title): \(labels.count)")
                .font(.headline)
                .monospacedDigit()
            ForEach(labels, id: \.self) { label in
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func finalRow(withReload: Bool) -> some View {
        HStack {
            Button(l10n.string("operation.done")) {
                controller.reset()
            }
            if withReload {
                Button(l10n.string("operation.reload")) {
                    Task { await controller.load() }
                }
            }
        }
    }
}

/// The preview's ordering choice, kept for the life of the screen (no
/// `@State` macro plugin in this build; the codebase keeps view state in
/// observable holders).
private final class PreviewSortState: ObservableObject {
    @Published var mode: PreviewSortMode = .size
}
