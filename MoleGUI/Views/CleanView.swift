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

    /// The whitelist editor's draft pattern. `@StateObject`: the object is
    /// created once per view identity and survives the pane re-initializations
    /// a monitor tick causes, so a typed pattern is not erased mid-edit
    /// (round-6 review M1).
    @StateObject private var patternDraft = PatternDraftState()

    private var clean: CleanModel { model.clean }

    var body: some View {
        // The detail pane pushes its nested lists in the same window (HIG:
        // "don't open new windows by default"); the system back button and the
        // window title follow the stack.
        NavigationStack(path: drillBinding) {
            rootPane
                .navigationDestination(for: CleanDrill.self) { target in
                    drilledPane(target)
                }
        }
    }

    private var rootPane: some View {
        // The idle, cancelled and failed panes are centered blocks (§8): they
        // fill the pane directly instead of riding the scroll view, which
        // pins its content to the top edge.
        Group {
            if clean.scanState == .scanning || clean.scanState == .ready {
                scrollHost
            } else {
                content
            }
        }
        // Scan-state panes cross-fade (.smooth; instant under Reduce Motion).
        .smoothPhaseChange(for: clean.scanState)
        // macOS 27 scroll edge effect: the unified toolbar band fades in while
        // scrolling (one edge effect per view; `.automatic`, never soft/hard).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        // HIG §1: one title above the whole split view — the pane owns it and
        // pushed panes override it with the nested list's name (§5).
        .navigationTitle(SidebarItem.clean.title(model.l10n))
        .toolbar { sectionToolbar }
        // The apply handler and the localized failure messages read this
        // snapshot; refresh it whenever the language changes.
        .task(id: l10n.languageIdentifier) { clean.setLocalization(l10n) }
    }

    private var scrollHost: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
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
        Binding(get: { model.cleanDrill.path },
                set: { newValue in
                    model.cleanDrill.path = newValue
                    model.cleanDrill.idTrail = Array(model.cleanDrill.idTrail
                        .prefix(newValue.count))
                })
    }

    private func push(_ id: String, _ target: CleanDrill) {
        model.cleanDrill.path.append(target)
        model.cleanDrill.idTrail.append(id)
    }

    // MARK: Toolbar

    /// The section action as a toolbar SF Symbol, mirrored by a menu command
    /// (`MoleCommands`); `.help` is the icon button's tooltip (§6.1). Round-2
    /// decision (coordinator): keep the system glass chip — macOS 27 system
    /// apps (Finder, and the system sidebar toggle itself) render every
    /// toolbar button on one, while the unbordered styles measured on this
    /// SDK (`.plain`, `.borderless`) draw a hairline capsule instead.
    /// Deliberate deviation from macos-components.md §1 "unbordered SF
    /// Symbols". While the scan runs the slot offers cancelling instead; the
    /// rescan belongs to a ready preview only — during the confirmation or an
    /// apply it would silently reset the workflow, and after a report the
    /// panel's own buttons take over.
    @ToolbarContentBuilder
    private var sectionToolbar: some ToolbarContent {
        ToolbarItem {
            if clean.scanState == .scanning {
                let cancelLabel = l10n.string("operation.cancel")
                Button(cancelLabel, systemImage: "xmark.circle") {
                    clean.cancel()
                }
                .help(cancelLabel)
            } else {
                let rescanLabel = l10n.string("clean.rescan")
                Button(rescanLabel, systemImage: "arrow.clockwise") {
                    Task { await clean.load() }
                }
                .help(rescanLabel)
                .disabled(!rescanEnabled)
            }
        }
    }

    private var rescanEnabled: Bool {
        if case .previewReady = clean.controller.phase { return true }
        return false
    }

    // MARK: States

    @ViewBuilder
    private var content: some View {
        switch clean.scanState {
        case .idle:
            // §8: the empty pane is the standard ContentUnavailableView form —
            // the section's symbol and title, one secondary line, and the
            // section's single prominent capsule action inside the component
            // (the toolbar's rescan stays disabled until a preview exists).
            EmptyStatePane(symbolName: "sparkles",
                           title: l10n.string("clean.emptyTitle"),
                           description: l10n.string("clean.idle"),
                           actionLabel: l10n.string("clean.previewAgain")) {
                Task { await clean.load() }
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
        OperationPanel(controller: clean.controller,
                       showsPreviewItems: false,
                       confirmNote: confirmNote,
                       applyGate: clean.applyGateNote(l10n),
                       confirmActionLabel: l10n.string("clean.apply.action"),
                       applyActionLabel: l10n.string("clean.apply.action"))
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
        if clean.preview != nil {
            lines.append(scopeText(clean.systemScopeActive))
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
                EmptyStatePane(symbolName: "tray",
                               title: l10n.string("clean.emptyTitle"),
                               description: l10n.string("clean.empty"),
                               actionLabel: l10n.string("clean.previewAgain")) {
                    Task { await clean.load() }
                }
            } else {
                rootLists(preview.categories)
            }
            whitelistSection
            panel
        }
    }

    // MARK: Header

    /// The section name is the window title and the action lives in the
    /// toolbar; the header keeps the preview's own facts: the local totals,
    /// the exclusion count and the scope of this run.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                        .monospacedDigit()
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
                            .monospacedDigit()
                        Text(l10n.string("clean.excludedNoRescan"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                HStack(spacing: 8) {
                    // The scope as a pop-up (macos-components.md §6.3: a
                    // pop-up holds mutually exclusive options and shows the
                    // current value): the lock icon and the active value sit
                    // in the line they describe (§5.1), the privileged option
                    // runs macOS's own sudo dialog. The value is the model's
                    // resolved scope (`systemScopeActive`), set only by a
                    // successful preview — the pop-up never keeps a view-local
                    // selection of its own. The option stays disabled off a
                    // ready preview — the confirmation and the apply keep
                    // their workflow.
                    let admin = clean.systemScopeActive
                    Menu {
                        Button {
                            Task { await clean.load() }
                        } label: {
                            Label(l10n.string("clean.scopeValue"),
                                  systemImage: "lock")
                        }
                        .disabled(admin)
                        Button {
                            Task { await clean.loadSystemPreview() }
                        } label: {
                            Label(l10n.string("clean.scopeOptionAdmin"),
                                  systemImage: "lock.open")
                        }
                        .disabled(admin || !rescanEnabled)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: admin ? "lock.open" : "lock")
                            Text(admin ? l10n.string("clean.scopeValueAdmin")
                                       : l10n.string("clean.scopeValue"))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .help(l10n.string("clean.systemPreviewNote"))
                    Spacer()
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
                .foregroundStyle(Color.warningText)
            Text(l10n.string("clean.staleList"))
                .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    private var cancelledPane: some View {
        // The cancelled/failed states as the system ContentUnavailableView
        // with the next-step button inside the component (hig42-design
        // macos-components.md §8, §12.6).
        ContentUnavailableView {
            Label(l10n.string("clean.cancelled"), systemImage: "stop.circle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            // The preview already ran once and was cancelled: the next step
            // retries it, not launches it (§8).
            Button(l10n.string("operation.retryPreview")) {
                Task { await clean.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var failurePane: some View {
        ContentUnavailableView {
            Label(failureText(clean.failure ?? .generic),
                  systemImage: "exclamationmark.triangle")
                .multilineTextAlignment(.center)
        } description: {
            EmptyView()
        } actions: {
            // The preview already ran once and failed: retry it (§8).
            Button(l10n.string("operation.retryPreview")) {
                Task { await clean.load() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// The root list: one System-Settings-style row per category (the group
    /// name, its local recount, a chevron) plus the CLI's raw stdout as a row.
    /// Tapping pushes the nested pane in the same window — an accordion of
    /// seven groups in one flow would break the one-disclosure rule
    /// (macos-components.md §6.3), and a pushed list keeps every level one
    /// click deep.
    private func rootLists(_ categories: [CleanCategory]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(categories, id: \.name) { category in
                let id = "category:\(category.name)"
                // The row carries everything the category holds — the full
                // count and volume of its items, not only the current
                // selection — plus the selection itself when it narrows the
                // set (the unticked and the protected items leave it, and no
                // rescan follows).
                let counted = category.items.filter { clean.isCounted(path: $0.path) }
                let fullBytes = category.items.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
                DrillRowView(id: id,
                             name: category.name,
                             symbolName: categorySymbol(category.name),
                             meta: "\(category.items.count) · \(bytes(fullBytes))",
                             badgeText: counted.count == category.items.count
                                 ? nil
                                 : l10n.string("clean.categorySelection",
                                               [counted.count]),
                             active: model.cleanDrill.idTrail.last == id) {
                    push(id, .category(category.name))
                }
            }
            DrillRowView(id: "cli", name: l10n.string("clean.cliOutput"),
                         symbolName: "terminal",
                         active: model.cleanDrill.idTrail.last == "cli") {
                push("cli", .cliOutput)
            }
        }
    }

    /// A monochrome symbol for a cleanup category: the icon covers everything
    /// the group holds or could hold (hig42-design §10: outline variants suit
    /// lists). A category the map does not know gets the neutral folder.
    private func categorySymbol(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("user essentials") { return "house" }
        if lower.contains("app caches") { return "archivebox" }
        if lower.contains("browsers") { return "globe" }
        if lower.contains("developer tools") { return "hammer" }
        if lower.contains("apps & utilities") { return "square.grid.2x2" }
        if lower.contains("application support") { return "folder" }
        return "folder"
    }

    /// One pushed pane: the category's items or the CLI's raw stdout. The
    /// window title follows the pane (HIG §5: the title matches the current
    /// pane); the stack's system back button pops it.
    @ViewBuilder
    private func drilledPane(_ target: CleanDrill) -> some View {
        ScrollView {
            // Lazy: a category holds up to ~1000 items; only the visible rows
            // (and those scrolled into view) are built — the eager ForEach
            // rebuilt every row on every model tick and stalled the scroll.
            LazyVStack(alignment: .leading, spacing: 6) {
                switch target {
                case .category(let name):
                    if let category = clean.preview?.categories
                        .first(where: { $0.name == name }) {
                        // B2: the preview list's ordering — by name, byte
                        // size or modification date; the choice lives in the
                        // model and survives repaints.
                        Picker(l10n.string("preview.sort"),
                               selection: Binding(get: { clean.itemSortMode },
                                                  set: { clean.itemSortMode = $0 })) {
                            Text(l10n.string("preview.sort.name")).tag(CleanItemSortMode.name)
                            Text(l10n.string("preview.sort.size")).tag(CleanItemSortMode.size)
                            Text(l10n.string("preview.sort.date")).tag(CleanItemSortMode.date)
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 180)
                        // The two per-row actions are different promises: the
                        // checkbox is this run's exclusion, the shield is the
                        // permanent whitelist. The caption says so in place.
                        Text(l10n.string("clean.selectionHint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(clean.sortedItems(category.items), id: \.path) { item in
                            cleanItemRow(item)
                        }
                    }
                case .cliOutput:
                    cliOutputBody(clean.preview?.stdoutText ?? "")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        .navigationTitle(drilledTitle(target))
    }

    private func drilledTitle(_ target: CleanDrill) -> String {
        switch target {
        case .category(let name):
            return name
        case .cliOutput:
            return l10n.string("clean.cliOutput")
        }
    }

    private func cliOutputBody(_ text: String) -> some View {
        Text(text.isEmpty ? " " : text)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One cleanup element, in the shared row anatomy: checkbox → name with
    /// its path underneath → the run status and the size → the shield. The
    /// vertical padding keeps the row's hit target at the 28pt minimum.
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
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if status != .included {
                // A critical state word: primary, never secondary — the item
                // left this run's totals (hig42-design R2: critical text is
                // label colour; the secondary colour is for meta only).
                Text(status == .inWhitelist
                     ? l10n.string("clean.statusProtected")
                     : l10n.string("clean.statusExcluded"))
                    .font(.caption2)
            }
            if let sizeText = localizedByteLabel(item.sizeBytes,
                                                 fallback: item.sizeLabel) {
                // An excluded item's size turns red and strikes through:
                // the item left this run's totals. The rendering is the
                // shared localized one — the ru locale reads «659 КБ»,
                // never the CLI's «659KB».
                Text(sizeText)
                    .monospacedDigit()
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
        .padding(.vertical, 4)
    }

    // MARK: CLI output and exclusions

    /// The whitelist editor in the System Settings list-editor pattern
    /// (macos-components.md §6.1): one grouped card — a Headline header with
    /// the add button, rows that share a single anatomy (the path on the left,
    /// the built-in mark as trailing secondary meta on the baseline), the
    /// removal at the row's trailing edge as a square icon-only button, and
    /// the add flow behind a popover (§4.2, §6.1 "…" on buttons that open
    /// another view).
    private var whitelistSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(l10n.string("clean.exclusions"))
                    .font(.headline)
                Spacer()
                Button(l10n.string("clean.exclusionsAddOpen"),
                       systemImage: "plus") {
                    patternDraft.isPresented = true
                }
                .buttonStyle(.borderless)
                .help(l10n.string("clean.exclusionsAddOpen"))
                .accessibilityLabel(l10n.string("clean.exclusionsAddOpen"))
                .popover(isPresented: Binding(
                    get: { patternDraft.isPresented },
                    set: { patternDraft.isPresented = $0 }
                ), arrowEdge: .bottom) {
                    addPatternPopover
                }
            }
            // The grouped card: the rows and their dividers live inside one
            // rounded container, like System Settings' list editors.
            VStack(spacing: 0) {
                if clean.whitelist.isEmpty {
                    Text(l10n.string("clean.exclusionsEmpty"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(Array(clean.whitelist.enumerated()), id: \.element) { index, pattern in
                    if index > 0 {
                        Divider().padding(.leading, 10)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(pattern)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 8)
                        if CleanModel.isUserPattern(pattern) {
                            // The square icon-only removal at the row's
                            // trailing edge, like the system list editors
                            // (§6.1): a visible bordered shell at the 28pt
                            // hit minimum, not a bare hyphen.
                            Button {
                                clean.unprotect(pattern: pattern)
                            } label: {
                                // The square icon-only removal of the system
                                // list editors (§6.1): a 28pt square at the
                                // row's trailing edge. The measured bordered
                                // shell was a 52×36pt rounded rect, so the
                                // square shell is drawn here instead —
                                // deliberate: `.bordered` cannot be squared.
                                Image(systemName: "minus")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 28, height: 28)
                                    .background(
                                        Color.primary.opacity(0.06),
                                        in: RoundedRectangle(
                                            cornerRadius: 6,
                                            style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(l10n.string("clean.unprotect"))
                            .accessibilityLabel(l10n.string("clean.unprotect"))
                        } else {
                            // Built-in special tokens are shown, not edited.
                            Text(l10n.string("clean.builtinPattern"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if let patternError = clean.patternError {
                Text(patternError)
                    .font(.caption)
                    .foregroundStyle(Color.warningText)
            }
        }
    }

    /// The add flow: the typed field and the system panel behind one popover —
    /// both go through the same validated flow, and every accepted change
    /// recomputes the rows locally — no rescan (§4.2: small input).
    private var addPatternPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(l10n.string("clean.exclusionsPlaceholder"),
                      text: $patternDraft.text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit(addPattern)
            HStack(spacing: 8) {
                Button(l10n.string("clean.exclusionsBrowse")) {
                    browseForPattern()
                }
                Spacer()
                Button(l10n.string("clean.exclusionsAdd")) {
                    addPattern()
                }
                .disabled(patternDraft.text
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
    }

    private func addPattern() {
        guard clean.addPattern(patternDraft.text) != nil else { return }
        patternDraft.text = ""
        patternDraft.isPresented = false
    }

    /// The system panel picks a directory or a file; its path goes through
    /// the same validated flow as the typed field.
    private func browseForPattern() {
        patternDraft.isPresented = false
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
        localizedByteCount(value)
    }
}

/// The whitelist editor's draft text holder (no `@State` macro plugin in
/// this build; the codebase keeps view state in observable holders).
private final class PatternDraftState: ObservableObject {
    @Published var text = ""
    /// The add popover's presentation flag.
    @Published var isPresented = false
}

/// A pushed pane in the Clean detail stack (HIG: drill-down in the same
/// window). The values are the data's own names, so a stale preview shows an
/// empty pane instead of crashing.
enum CleanDrill: Hashable {
    case category(String)
    case cliOutput
}
