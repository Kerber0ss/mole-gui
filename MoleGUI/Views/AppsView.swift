import SwiftUI

/// The Apps section: the application catalog from `mo uninstall --list` with
/// icons, search, ordering and the Homebrew / Running / System badges, and
/// the per-app removal preview — the files Mole would remove with the app —
/// confirmed through the shared workflow and moved to the system Trash only.
///
/// A Homebrew Cask is preview-only: its controller carries no apply handler,
/// so the panel never offers applying it (the CLI would route the removal
/// through `brew uninstall`, outside the Trash-only rule), and the pane says
/// so. All view state lives in the observable models — the build resolves no
/// SwiftUI state macro.
struct AppsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    private var apps: AppsModel { model.apps }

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
        .task(id: l10n.languageIdentifier) { apps.setLocalization(l10n) }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch apps.scanState {
        case .idle:
            Text(l10n.string("apps.idle"))
                .foregroundStyle(.secondary)
        case .scanning:
            scanningRow
        case .cancelled:
            cancelledPane
        case .failed:
            failurePane
        case .ready:
            readyContent
        }
    }

    private var scanningRow: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(l10n.string("apps.scanning"))
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel(l10n.string("apps.scanning"))
    }

    @ViewBuilder
    private var readyContent: some View {
        if apps.apps.isEmpty {
            EmptyStatePane(text: l10n.string("apps.empty"),
                           symbolName: "square.grid.2x2")
        } else {
            searchAndSort
            catalogList
            if let selected = apps.selectedApp {
                Divider()
                detailsPane(selected)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Text(l10n.string("apps.heading"))
                .font(.title2.weight(.semibold))
            Spacer()
            if apps.scanState == .scanning {
                Button(l10n.string("operation.cancel")) {
                    apps.cancel()
                }
                .controlSize(.small)
            } else {
                Button(l10n.string("apps.refresh")) {
                    Task { await apps.load() }
                }
                // An apply in flight owns the pane: its report, progress and
                // history record must survive, so the refresh is disabled.
                .disabled(apps.isApplyActive)
                .controlSize(.small)
            }
        }
    }

    private var cancelledPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "stop.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(l10n.string("apps.cancelled"))
                .foregroundStyle(.secondary)
            Button(l10n.string("apps.refresh")) {
                Task { await apps.load() }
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
            Text(failureText(apps.failure ?? .generic))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(l10n.string("operation.tryAgain")) {
                Task { await apps.load() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    private func failureText(_ failure: AppsFailure) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("apps.error.unavailable")
        case .timedOut:
            return l10n.string("apps.error.timedOut")
        case .failed(let detail):
            return l10n.string("apps.error.failed", [detail])
        case .launch(let detail):
            return l10n.string("apps.error.launch", [detail])
        case .generic:
            return l10n.string("apps.error.generic")
        }
    }

    // MARK: Search and sorting

    /// The search field and the ordering picker. Both bind straight to the
    /// model (the filtering and ordering live there, not here).
    private var searchAndSort: some View {
        HStack(spacing: 8) {
            TextField(l10n.string("apps.search"), text: Binding(
                get: { apps.searchText },
                set: { apps.searchText = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 260)

            Spacer()

            Picker(l10n.string("apps.sort"), selection: Binding(
                get: { apps.sortMode },
                set: { apps.sortMode = $0 }
            )) {
                Text(l10n.string("apps.sort.name")).tag(AppsSortMode.name)
                Text(l10n.string("apps.sort.size")).tag(AppsSortMode.size)
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 180)
        }
    }

    // MARK: Catalog list

    private var catalogList: some View {
        // Lazy: a catalog of 100+ applications must not build every row up
        // front; only the visible ones (and those scrolled into view) exist.
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(apps.visibleApps) { entry in
                appRow(entry)
            }
        }
    }

    private func appRow(_ entry: AppEntry) -> some View {
        let selected = apps.selectedApp?.id == entry.id
        return Button {
            apps.select(entry)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                    .resizable()
                    .frame(width: 24, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.name)
                        badges(entry)
                    }
                    Text(entry.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if !entry.sizeLabel.isEmpty {
                    Text(entry.sizeLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        // While an apply runs the selection is ignored (the running
        // controller keeps its report), so the rows are disabled to make the
        // frozen pane honest.
        .disabled(apps.isApplyActive)
        .accessibilityLabel(entry.name)
    }

    @ViewBuilder
    private func badges(_ entry: AppEntry) -> some View {
        if apps.isHomebrew(entry) {
            badge(l10n.string("apps.source.homebrew"))
        }
        if apps.isRunning(entry) {
            badge(l10n.string("apps.running"))
        }
        if apps.isSystem(entry) {
            badge(l10n.string("apps.system"))
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
    }

    // MARK: Selected app details

    @ViewBuilder
    private func detailsPane(_ entry: AppEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                    .resizable()
                    .frame(width: 32, height: 32)
                Text(entry.name)
                    .font(.headline)
                badges(entry)
            }
            detailRow(l10n.string("apps.detail.path"), entry.path)
            if let bundleId = entry.bundleId {
                detailRow(l10n.string("apps.detail.bundleId"), bundleId)
            }
            if !entry.source.isEmpty {
                detailRow(l10n.string("apps.detail.source"), entry.source)
            }
            detailRow(l10n.string("apps.detail.size"),
                      entry.sizeLabel.isEmpty
                          ? l10n.string("analyze.sizeUnknown")
                          : entry.sizeLabel)

            // The warnings the apply gate would act on: a Cask is never
            // moved, and a running app is not moved while it runs.
            if apps.isHomebrew(entry) {
                warningRow(l10n.string("apps.previewOnly"))
            }
            if apps.isRunning(entry) {
                warningRow(l10n.string("apps.skip.running"))
            }

            if let controller = apps.controller {
                OperationPanel(controller: controller,
                               showsPreviewItems: true,
                               confirmNote: l10n.string("apps.confirmNote"))
                if let removalPreview = apps.removalPreview,
                   !removalPreview.stdoutText.isEmpty {
                    cliOutputDisclosure(removalPreview.stdoutText)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
            Spacer()
        }
    }

    private func warningRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    private func cliOutputDisclosure(_ text: String) -> some View {
        DisclosureGroup {
            Text(text.isEmpty ? " " : text)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(l10n.string("apps.cliOutput"))
                .font(.subheadline)
        }
    }
}