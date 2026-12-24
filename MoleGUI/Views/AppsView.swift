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
    @EnvironmentObject private var hover: DrillHoverState
    @Environment(\.l10n) private var l10n

    /// The CLI output card's presentation flag. `@StateObject`, not
    /// `@ObservedObject`: the autoclosure runs once per view identity and the
    /// wrapper keeps that object across struct re-initializations, while an
    /// `@ObservedObject` initializer runs on every one — and RootView re-renders
    /// the pane on every monitor tick, which collapsed the open card within a
    /// poll interval (round-6 review M1).
    @StateObject private var cliOutputDraft = CliOutputDraftState()

    private var apps: AppsModel { model.apps }

    var body: some View {
        // The detail pane pushes the app's details in the same window (HIG:
        // "don't open new windows by default"); the system back button and the
        // window title follow the stack.
        NavigationStack(path: drillBinding) {
            rootPane
                .navigationDestination(for: AppsDrill.self) { target in
                    drilledPane(target)
                }
        }
    }

    private var rootPane: some View {
        // The idle, cancelled and failed panes are centered blocks (§8): they
        // fill the pane directly instead of riding the scroll view, which
        // pins its content to the top edge.
        Group {
            if apps.scanState == .scanning || apps.scanState == .ready {
                scrollHost
            } else {
                content
            }
        }
        // Scan-state panes cross-fade (.smooth; instant under Reduce Motion).
        .smoothPhaseChange(for: apps.scanState)
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        // HIG §1: one title above the whole split view — the pane owns it and
        // pushed panes override it with the nested list's name (§5).
        .navigationTitle(SidebarItem.apps.title(model.l10n))
        .toolbar { sectionToolbar }
        // The apply handler and the localized failure messages read this
        // snapshot; refresh it whenever the language changes.
        .task(id: l10n.languageIdentifier) { apps.setLocalization(l10n) }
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
        Binding(get: { model.appsDrill.path },
                set: { newValue in
                    model.appsDrill.path = newValue
                    model.appsDrill.idTrail = Array(model.appsDrill.idTrail
                        .prefix(newValue.count))
                })
    }

    private func push(_ id: String, _ target: AppsDrill) {
        model.appsDrill.path.append(target)
        model.appsDrill.idTrail.append(id)
    }

    // MARK: Toolbar

    /// The section action as a toolbar SF Symbol, mirrored by a menu command
    /// (`MoleCommands`); `.help` is the icon button's tooltip (§6.1). Round-2
    /// decision (coordinator): the system glass chip — see the Clean toolbar
    /// comment. While the list runs the slot offers cancelling instead; an
    /// apply in flight owns the pane, so the refresh is disabled rather than a
    /// silent no-op.
    @ToolbarContentBuilder
    private var sectionToolbar: some ToolbarContent {
        ToolbarItem {
            if apps.scanState == .scanning {
                let cancelLabel = l10n.string("operation.cancel")
                Button(cancelLabel, systemImage: "xmark.circle") {
                    apps.cancel()
                }
                .help(cancelLabel)
            } else {
                let refreshLabel = l10n.string("apps.refresh")
                Button(refreshLabel, systemImage: "arrow.clockwise") {
                    Task { await apps.load() }
                }
                .help(refreshLabel)
                .disabled(apps.isApplyActive)
            }
        }
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch apps.scanState {
        case .idle:
            // §8: the standard ContentUnavailableView form — the section's
            // symbol and title, one secondary line, and the single prominent
            // capsule action inside the component (the mockup's shape).
            EmptyStatePane(symbolName: "square.grid.2x2",
                           title: l10n.string("apps.emptyTitle"),
                           description: l10n.string("apps.idle"),
                           actionLabel: l10n.string("apps.refresh")) {
                Task { await apps.load() }
            }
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
            EmptyStatePane(symbolName: "square.grid.2x2",
                           title: l10n.string("apps.emptyTitle"),
                           description: l10n.string("apps.empty"),
                           actionLabel: l10n.string("apps.refresh")) {
                Task { await apps.load() }
            }
        } else {
            searchAndSort
            catalogList
        }
    }

    private var cancelledPane: some View {
        // The system ContentUnavailableView with the next-step button inside
        // the component (macos-components.md §8, §12.6).
        ContentUnavailableView {
            Label(l10n.string("apps.cancelled"), systemImage: "stop.circle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            Button(l10n.string("apps.refresh")) {
                Task { await apps.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var failurePane: some View {
        ContentUnavailableView {
            Label(failureText(apps.failure ?? .generic),
                  systemImage: "exclamationmark.triangle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            Button(l10n.string("operation.tryAgain")) {
                Task { await apps.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        let id = "app:\(entry.path)"
        // The row highlights while the pointer is over it or while its pane is
        // on top of the stack — like system list rows.
        let highlighted = hover.id == id
            || model.appsDrill.idTrail.last == id
        return Button {
            apps.select(entry)
            push(id, .app(entry.path))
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
                if let sizeText = localizedByteLabel(entry.sizeBytes,
                                                     fallback: entry.sizeLabel) {
                    Text(sizeText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(12)
            .background(highlighted ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hover.id = inside ? id : (hover.id == id ? nil : hover.id)
        }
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

    /// The pushed app pane: the selected app's details and its removal
    /// workflow. The window title follows the pane (HIG §5: the title matches
    /// the current pane); the stack's system back button pops it.
    @ViewBuilder
    private func drilledPane(_ target: AppsDrill) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let entry = apps.apps.first(where: { $0.path == target.appPath }) {
                    detailsBody(entry)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        .navigationTitle(
            apps.apps.first(where: { $0.path == target.appPath })?.name ?? "")
    }

    @ViewBuilder
    private func detailsBody(_ entry: AppEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: entry.path))
                    .resizable()
                    .frame(width: 32, height: 32)
                // The app's name is the window title of this pane (HIG §1: one
                // title above the split view) — the content does not repeat it.
                badges(entry)
            }
            // The app's facts as one grouped card: key-value rows that share
            // a single anatomy and the dividers inside one rounded container,
            // like the System Settings list editors (hig42-design
            // macos-components.md §6.1; the same card as the Clean whitelist).
            VStack(spacing: 0) {
                detailRow(l10n.string("apps.detail.path"), entry.path)
                if let bundleId = entry.bundleId {
                    Divider().padding(.leading, 10)
                    detailRow(l10n.string("apps.detail.bundleId"), bundleId)
                }
                if !entry.source.isEmpty {
                    Divider().padding(.leading, 10)
                    detailRow(l10n.string("apps.detail.source"), entry.source)
                }
                Divider().padding(.leading, 10)
                // The row names exactly what the value is (round-7 R7-1): the
                // app bundle's size, distinct from the removal total below.
                detailRow(l10n.string("apps.detail.sizeApp"),
                          localizedByteLabel(entry.sizeBytes,
                                             fallback: entry.sizeLabel)
                              ?? l10n.string("analyze.sizeUnknown"),
                          monospaced: true)
                // What the operation actually takes: the app plus every
                // leftover file. The sum comes from the same preview data —
                // no new scan (round-7 R7-1).
                if let preview = apps.removalPreview {
                    Divider().padding(.leading, 10)
                    detailRow(l10n.string("apps.totalToRemove"),
                              localizedByteLabel(preview.totalBytes,
                                                 fallback: "")
                                  ?? l10n.string("analyze.sizeUnknown"),
                              monospaced: true)
                }
            }
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            // The warnings the apply gate would act on: a Cask is never
            // moved, and a running app is not moved while it runs.
            if apps.isHomebrew(entry) {
                warningRow(l10n.string("apps.previewOnly"))
            }
            if apps.isRunning(entry) {
                warningRow(l10n.string("apps.skip.running"))
            }
            // B1: the objects that need admin rights are named before the
            // apply, so the sudo dialog of the confirmation is never a
            // surprise.
            if !apps.adminRequiredPaths.isEmpty {
                warningRow(l10n.string("apps.adminNotice",
                                       [apps.adminRequiredPaths.count]))
            }

            if let controller = apps.controller {
                // The confirmation names the concrete operation: its primary
                // button carries the action's own verb and the card opens
                // with what the removal consists of.
                OperationPanel(controller: controller,
                               showsPreviewItems: true,
                               confirmNote: confirmNote,
                               // The composition carries the removal total
                               // too (round-7 R7-1): what the Trash receives
                               // is the app plus its leftovers, as one sum.
                               confirmComposition: l10n.string(
                                   "apps.confirm.composition",
                                   [entry.name,
                                    apps.removalPreview.flatMap {
                                        localizedByteLabel($0.totalBytes,
                                                           fallback: "")
                                    } ?? l10n.string("analyze.sizeUnknown")]),
                               confirmActionLabel: l10n.string(
                                   "apps.confirm.action", [entry.name]))
                if let removalPreview = apps.removalPreview,
                   !removalPreview.stdoutText.isEmpty {
                    cliOutputCard(removalPreview.stdoutText)
                }
            }
        }
    }

    private func detailRow(_ key: String, _ value: String,
                           monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
                // Wide enough for the longest label of the card («Размер
                // приложения», «Всего к удалению») so none wraps (R7-1).
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(monospaced ? Font.body.monospacedDigit() : Font.body)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
    }

    /// The confirmation warning: the shared removal note plus, when some
    /// objects need admin rights, the line naming that (the apply opens the
    /// system sudo dialog for exactly those objects).
    private var confirmNote: String {
        var lines = [l10n.string("apps.confirmNote")]
        if !apps.adminRequiredPaths.isEmpty {
            lines.append(l10n.string("apps.confirmNeedsAdmin",
                                     [apps.adminRequiredPaths.count]))
        }
        return lines.joined(separator: "\n")
    }

    private func warningRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.warningText)
            Text(text)
                .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    /// The CLI's raw stdout in the shared content-card pattern: a Headline
    /// header with its toggle at the trailing edge, and the text itself in a
    /// regularMaterial card with its own scroll view — a diagnostic block of
    /// any length stays inside the card instead of stretching the pane
    /// (macos-components.md §6.1; the same card as the Clean whitelist and
    /// the confirmation). The DisclosureGroup it replaces did not take mouse
    /// clicks in this build (round-5 diagnosis: its hit region desynced from
    /// the drawn frame), and its state died with the pane.
    private func cliOutputCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // The whole header row is the toggle: a lone chevron measured a
            // 9×5.5pt frame in this build — below the 28pt hit minimum and
            // hard to land on — so the row carries the target (the same
            // anatomy as the menu-bar rows), with the chevron as its trailing
            // affordance and the tooltip on the row (§6.1).
            Button {
                cliOutputDraft.isPresented.toggle()
            } label: {
                HStack(spacing: 8) {
                    Text(l10n.string("apps.cliOutput"))
                        .font(.headline)
                    Spacer(minLength: 8)
                    Image(systemName: cliOutputDraft.isPresented
                          ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(cliOutputDraft.isPresented
                  ? l10n.string("apps.cliOutputHide")
                  : l10n.string("apps.cliOutputShow"))
            .accessibilityLabel(cliOutputDraft.isPresented
                                ? l10n.string("apps.cliOutputHide")
                                : l10n.string("apps.cliOutputShow"))
            if cliOutputDraft.isPresented {
                ScrollView {
                    Text(text.isEmpty ? " " : text)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 180)
                .background(.regularMaterial,
                            in: RoundedRectangle(cornerRadius: 10,
                                                 style: .continuous))
            }
        }
    }
}

/// The CLI output card's presentation flag (no `@State` macro plugin in this
/// build; the codebase keeps view state in observable holders).
private final class CliOutputDraftState: ObservableObject {
    @Published var isPresented = false
}

/// A pushed pane in the Apps detail stack (HIG: drill-down in the same
/// window). The value is the app's own path, so a stale catalog shows an
/// empty pane instead of crashing.
enum AppsDrill: Hashable {
    case app(String)

    var appPath: String {
        if case .app(let path) = self { return path }
        return ""
    }
}