import SwiftUI

/// The Clean section: `mo clean --dry-run` grouped by the CLI's categories,
/// with the whitelist exclusions, the shared confirm/apply/report workflow and
/// an honest picture of what a run actually did.
///
/// Dry-run preview is the only automatic behaviour. Applying requires an
/// explicit confirmation and moves confirmed objects to the system Trash
/// only; Trash contents and protected locations are never applied, and the
/// confirmation says so. The CLI's own stdout stays available as diagnostics.
struct CleanView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    private var clean: CleanModel { model.clean }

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
        .task(id: l10n.languageIdentifier) { clean.setLocalization(l10n) }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch clean.scanState {
        case .idle:
            Text(l10n.string("clean.idle"))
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
        OperationPanel(controller: clean.controller,
                       showsPreviewItems: false,
                       confirmNote: l10n.string("clean.confirmNote"))
    }

    @ViewBuilder
    private var readyContent: some View {
        if let preview = clean.preview {
            if !preview.listFresh {
                staleBanner
            }
            if preview.categories.isEmpty {
                EmptyStatePane(text: l10n.string("clean.empty"), symbolName: "tray")
            } else {
                categorySections(preview.categories)
            }
            cliOutputDisclosure(preview.stdoutText)
            whitelistSection
            panel
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.string("clean.heading"))
                    .font(.title2.weight(.semibold))
                Spacer()
                if clean.scanState == .scanning {
                    Button(l10n.string("operation.cancel")) {
                        clean.cancel()
                    }
                    .controlSize(.small)
                } else {
                    Button(l10n.string("clean.rescan")) {
                        Task { await clean.load() }
                    }
                    .controlSize(.small)
                }
            }
            if let preview = clean.preview {
                HStack(spacing: 8) {
                    // `%2$d` takes an integer: a String under `%d` prints
                    // garbage, so the count crosses as `Int`.
                    Text(l10n.string("clean.previewSummary",
                                     [bytes(preview.totalBytes),
                                      Int(preview.itemCount)]))
                        .font(.callout)
                    if let summary = preview.summary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }
            }
        }
    }

    private var staleBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(l10n.string("clean.staleList"))
                .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    private var cancelledPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "stop.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(l10n.string("clean.cancelled"))
                .foregroundStyle(.secondary)
            Button(l10n.string("clean.previewAgain")) {
                Task { await clean.load() }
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
            Text(failureText(clean.failure ?? .generic))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(l10n.string("operation.tryAgain")) {
                Task { await clean.load() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    private func failureText(_ failure: CleanFailure) -> String {
        switch failure {
        case .unavailable:
            l10n.string("clean.error.unavailable")
        case .timedOut:
            l10n.string("clean.error.timedOut")
        case .failed(let detail):
            l10n.string("clean.error.failed", [detail])
        case .launch(let detail):
            l10n.string("clean.error.launch", [detail])
        case .generic:
            l10n.string("clean.error.generic")
        }
    }

    // MARK: Categories

    private func categorySections(_ categories: [CleanCategory]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(categories, id: \.self) { category in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(category.items, id: \.path) { item in
                            cleanItemRow(item)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 8) {
                        Text(category.name)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(category.items.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func cleanItemRow(_ item: CleanItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(CleanModel.displayName(of: item.path))
                    if clean.trashPaths.contains(item.path) {
                        // The GUI never applies Trash contents; say so here
                        // instead of letting the apply skip it silently.
                        Label(l10n.string("clean.inTrash"), systemImage: "trash")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(item.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if !item.sizeLabel.isEmpty {
                Text(item.sizeLabel)
                    .foregroundStyle(.secondary)
            }
            Button {
                clean.protect(path: item.path)
            } label: {
                Image(systemName: "shield")
            }
            .buttonStyle(.borderless)
            .help(l10n.string("clean.protect"))
            .accessibilityLabel(l10n.string("clean.protect"))
        }
    }

    // MARK: CLI output and exclusions

    private func cliOutputDisclosure(_ text: String) -> some View {
        DisclosureGroup {
            Text(text.isEmpty ? " " : text)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(l10n.string("clean.cliOutput"))
                .font(.subheadline)
        }
    }

    private var whitelistSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l10n.string("clean.exclusions"))
                .font(.subheadline.weight(.semibold))
            if clean.whitelist.isEmpty {
                Text(l10n.string("clean.exclusionsEmpty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(clean.whitelist, id: \.self) { pattern in
                HStack(spacing: 8) {
                    Text(pattern)
                        .font(.caption)
                        .textSelection(.enabled)
                    Spacer()
                    if CleanModel.isUserPattern(pattern) {
                        Button {
                            clean.unprotect(pattern: pattern)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(l10n.string("clean.unprotect"))
                        .accessibilityLabel(l10n.string("clean.unprotect"))
                    } else {
                        // Built-in special tokens are shown, not edited.
                        Text(l10n.string("clean.builtinPattern"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}