import AppKit
import SwiftUI

/// The Clean section at full parity with `mo clean` (PLAN.md 06.1):
/// `mo clean --dry-run` grouped by the CLI's categories, the whitelist
/// exclusions with an editor, and the shared confirm/apply/report workflow.
///
/// Dry-run preview is the only automatic behaviour. Applying requires an
/// explicit confirmation and runs one `mo clean` call — the CLI removes
/// everything itself, irreversibly; the confirmation says so, shows the
/// scope and keeps the Apply button behind the release gate until the build
/// unlocks it. The CLI's own stdout stays available as diagnostics.
struct CleanView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    /// The whitelist editor's draft pattern: the build resolves no macro
    /// plugin for `@State` (the codebase keeps view state in observable
    /// holders), so the field's text lives here.
    @ObservedObject private var patternDraft = PatternDraftState()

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
                       confirmNote: confirmNote,
                       applyGate: clean.applyGateNote(l10n))
    }

    /// The confirmation warning: the CLI's own semantics — irreversible
    /// `rm -rf`, a possible `~/.Trash` emptying, no undo, the Mole whitelist
    /// as the only path protection — plus the scope this preview runs at and,
    /// when the apply really carries exclusions, the note that the unticked
    /// items leave this run only (through the temporary whitelist block).
    /// The shielded items need no line of their own: the whitelist sentence
    /// above already covers their permanent protection. Applying rescans
    /// from scratch, which the note itself states.
    private var confirmNote: String {
        var lines = [l10n.string("clean.confirmNote")]
        if let preview = clean.preview {
            lines.append(scopeText(preview.systemPreviewIncluded))
        }
        if !clean.applyExclusions.isEmpty {
            lines.append(l10n.string("clean.confirmExcluded"))
        }
        return lines.joined(separator: "\n")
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
                } else if case .previewReady = clean.controller.phase {
                    // The rescan belongs to a ready preview only: during the
                    // confirmation or an apply it would silently reset the
                    // workflow, and after a report the panel's own buttons
                    // take over.
                    Button(l10n.string("clean.rescan")) {
                        Task { await clean.load() }
                    }
                    .controlSize(.small)
                }
            }
            if let preview = clean.preview {
                HStack(spacing: 8) {
                    // The totals are the local recount of the selection:
                    // the unticked and the protected items leave them, and
                    // no rescan follows. `%2$d` takes an integer: a String
                    // under `%d` prints garbage, so the count crosses as
                    // `Int`.
                    Text(l10n.string("clean.previewSummary",
                                     [bytes(clean.includedBytes),
                                      clean.includedCount]))
                        .font(.callout)
                    if let summary = preview.summary {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }
                if clean.excludedCount > 0 {
                    // What the selection took out of the totals — and the
                    // reminder that no rescan is behind it.
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.string("clean.excludedSummary",
                                         [bytes(clean.excludedBytes),
                                          clean.excludedCount]))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(l10n.string("clean.excludedNoRescan"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 8) {
                    // The scope indicator: whether the system section is in
                    // this preview — visible before any confirmation.
                    Label(scopeText(preview.systemPreviewIncluded),
                          systemImage: preview.systemPreviewIncluded
                          ? "lock.open" : "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !preview.systemPreviewIncluded,
                       case .previewReady = clean.controller.phase {
                        // The system section needs the privileged preview;
                        // macOS shows its own dialog inside the session.
                        // Offered on a ready preview only — the
                        // confirmation and the apply keep their workflow.
                        Button(l10n.string("clean.systemPreviewButton")) {
                            Task { await clean.loadSystemPreview() }
                        }
                        .controlSize(.small)
                        .help(l10n.string("clean.systemPreviewNote"))
                        .accessibilityHint(l10n.string("clean.systemPreviewNote"))
                    }
                }
            }
        }
    }

    private func scopeText(_ admin: Bool) -> String {
        admin ? l10n.string("clean.scopeAdmin") : l10n.string("clean.scopeUser")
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
                        // The category subtotal is the local recount of the
                        // selection: the unticked and the protected items
                        // leave it, and no rescan follows.
                        let counted = category.items.filter { clean.isCounted(path: $0.path) }
                        Text("\(counted.count) · \(bytes(counted.reduce(0) { $0 + ($1.sizeBytes ?? 0) }))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func cleanItemRow(_ item: CleanItem) -> some View {
        let status = clean.itemStatus(of: item.path)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The checkbox excludes the item from this run only — the apply
            // carries it as an exclusion; the next preview forgets it.
            Toggle(isOn: Binding(
                get: { !clean.isDeselected(path: item.path) },
                set: { _ in clean.toggle(path: item.path) }
            )) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(l10n.string("clean.checkboxHint"))
            .accessibilityLabel(l10n.string("clean.checkboxHint"))
            VStack(alignment: .leading, spacing: 2) {
                Text(CleanModel.displayName(of: item.path))
                Text(item.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if status != .included {
                Text(status == .inWhitelist
                     ? l10n.string("clean.statusProtected")
                     : l10n.string("clean.statusExcluded"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !item.sizeLabel.isEmpty {
                // An excluded item's size turns red and strikes through:
                // the item left this run's totals.
                Text(item.sizeLabel)
                    .foregroundStyle(status == .included
                        ? AnyShapeStyle(HierarchicalShapeStyle.secondary)
                        : AnyShapeStyle(Color.red))
                    .strikethrough(status != .included)
            }
            // The shield protects the path permanently: the whitelist file
            // gains the pattern and the row leaves the totals right away —
            // no dry run, no rescan.
            Button {
                clean.protect(path: item.path)
            } label: {
                Image(systemName: status == .inWhitelist
                      ? "shield.lefthalf.filled" : "shield")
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
        VStack(alignment: .leading, spacing: 6) {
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
            // The editor: a typed pattern or the system panel; both go
            // through the same validated flow, and every accepted change
            // recomputes the rows locally — no rescan.
            HStack(spacing: 6) {
                TextField(l10n.string("clean.exclusionsPlaceholder"),
                          text: $patternDraft.text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addPattern)
                Button(l10n.string("clean.exclusionsBrowse")) {
                    browseForPattern()
                }
                Button(l10n.string("clean.exclusionsAdd")) {
                    addPattern()
                }
                .disabled(patternDraft.text
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let patternError = clean.patternError {
                Text(patternError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func addPattern() {
        guard clean.addPattern(patternDraft.text) != nil else { return }
        patternDraft.text = ""
    }

    /// The system panel picks a directory or a file; its path goes through
    /// the same validated flow as the typed field.
    private func browseForPattern() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l10n.string("clean.exclusionsAdd")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if clean.addPattern(url.path) != nil {
            patternDraft.text = ""
        }
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

/// The whitelist editor's draft text holder (no `@State` macro plugin in
/// this build; the codebase keeps view state in observable holders).
private final class PatternDraftState: ObservableObject {
    @Published var text = ""
}
