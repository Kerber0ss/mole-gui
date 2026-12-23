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
    @Environment(\.l10n) private var l10n

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch controller.phase {
            case .idle:
                Button(l10n.string("operation.preview")) {
                    Task { await controller.load() }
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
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
                ForEach(preview.items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label)
                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let size = item.size {
                            Text(size)
                                .foregroundStyle(.secondary)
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
                    // the button unavailable and explains why.
                    Button(l10n.string("operation.apply")) {
                        controller.requestConfirmation()
                    }
                    .disabled(true)
                    .help(applyGate)
                    Text(applyGate)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button(l10n.string("operation.apply")) {
                        controller.requestConfirmation()
                    }
                }
            }
        }
    }

    private var confirmationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.string("operation.confirm.message"))
            if let confirmNote {
                Text(confirmNote)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(l10n.string("operation.confirm.cancel")) {
                    controller.cancelConfirmation()
                }
                .keyboardShortcut(.cancelAction)
                // No default keyboard shortcut: an ordinary Enter must never
                // confirm the applying action.
                Button(l10n.string("operation.confirm.apply")) {
                    controller.applyConfirmed()
                }
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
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
                        .font(.subheadline.weight(.semibold))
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
                .font(.subheadline.weight(.semibold))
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
