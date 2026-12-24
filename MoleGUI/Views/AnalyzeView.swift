import AppKit
import QuickLookUI
import SwiftUI

/// The Analyze section: an interactive treemap over `mo analyze --json` data.
///
/// Mole reports one directory level per invocation and no progress, so the
/// view scans one level per click: clicking a directory tile enters it, the
/// breadcrumbs and ⌘↑ go back up, and the actions (Finder, Quick Look, Trash)
/// work on the selected entry. The loading indicator is indeterminate because
/// the CLI reports no progress; a partial scan is labelled with the Full Disk
/// Access hint, and the Trash is the only removal path.
struct AnalyzeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n
    @Environment(\.colorScheme) private var colorScheme

    private var analyze: AnalyzeModel { model.analyze }

    var body: some View {
        contentPane
            // The toolbar and the title live on the pane wrapper, so every
            // state pane keeps the same toolbar slot and the same window title.
            .toolbar { sectionToolbar }
            .navigationTitle(SidebarItem.analyze.title(model.l10n))
            // Pane swaps cross-fade (.smooth; instant under Reduce Motion).
            .smoothPhaseChange(for: contentState)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusable()
            .onKeyPress(phases: [.down]) { press in
                guard press.key == .upArrow, press.modifiers == .command else {
                    return .ignored
                }
                if analyze.canGoUp {
                    analyze.goUp()
                }
                return .handled
            }
            .alert(l10n.string("analyze.moveToTrash"), isPresented: Binding(
                get: { analyze.pendingTrash != nil },
                set: { if !$0 { analyze.dismissTrash() } }
            )) {
                Button(l10n.string("analyze.moveToTrash"), role: .destructive) {
                    if let token = analyze.pendingTrash {
                        analyze.confirmTrash(token: token)
                    }
                }
                Button(l10n.string("operation.cancel"), role: .cancel) {
                    analyze.dismissTrash()
                }
            } message: {
                if let entry = analyze.pendingTrash?.entry {
                    Text(l10n.string("analyze.trashConfirm", [entry.name]))
                }
            }
    }

    @ViewBuilder
    private var contentPane: some View {
        switch contentState {
        case .start:
            startPane
        case .loading:
            loadingPane
        case .error:
            errorPane
        case .content:
            contentScroll
        }
    }

    private enum ContentState: Equatable {
        case start
        case loading
        case error
        case content
    }

    private var contentState: ContentState {
        if analyze.phase == .idle && analyze.directory == nil { return .start }
        if analyze.phase == .loading && analyze.directory == nil { return .loading }
        if analyze.phase == .failed && analyze.directory == nil { return .error }
        return .content
    }

    // MARK: Start, loading and error panes

    /// The start state: the standard ContentUnavailableView form (§8) — the
    /// section's symbol and title, one secondary line, and the single
    /// prominent capsule action inside the component. The location chooser
    /// collapses into the system panel: one honest next step per pane, the
    /// same shape the user's mockup fixes for every empty pane.
    private var startPane: some View {
        EmptyStatePane(symbolName: "chart.pie",
                       title: l10n.string("analyze.emptyTitle"),
                       description: l10n.string("analyze.start"),
                       actionLabel: l10n.string("analyze.browse")) {
            browseForPanel()
        }
    }

    /// The empty pane's next step: the system panel; its path goes through
    /// the same load flow as the menu commands.
    private func browseForPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = l10n.string("analyze.browse")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A chosen path gets the long scan bound: a whole volume or a deep
        // home can legitimately scan for minutes (hig42-design §8: a long
        // operation says what is happening and stays interruptible).
        analyze.load(path: url.path, profile: .chosen)
    }

    // MARK: Toolbar

    /// The section action as a toolbar SF Symbol, mirrored by a menu command
    /// (`MoleCommands`); `.help` is the icon button's tooltip (§6.1). Round-2
    /// decision (coordinator): the system glass chip — see the Clean toolbar
    /// comment. While a scan runs the slot offers cancelling instead; the
    /// rescan needs a directory to rescan.
    @ToolbarContentBuilder
    private var sectionToolbar: some ToolbarContent {
        ToolbarItem {
            if analyze.isLoading {
                let cancelLabel = l10n.string("operation.cancel")
                Button(cancelLabel, systemImage: "xmark.circle") {
                    analyze.cancel()
                }
                .help(cancelLabel)
            } else {
                let rescanLabel = l10n.string("analyze.rescan")
                Button(rescanLabel, systemImage: "arrow.clockwise") {
                    // The explicit Rescan ignores the visited-directory cache.
                    analyze.rescan()
                }
                .help(rescanLabel)
                .disabled(analyze.directory == nil)
            }
        }
    }

    private var loadingPane: some View {
        VStack(spacing: 10) {
            // Indeterminate: Mole reports no progress while it scans. The
            // elapsed readout keeps the wait honest (§8: progress accurate,
            // the operation interruptible).
            ProgressView()
            Text(l10n.string("analyze.scanning", [analyze.scanningPath ?? ""]))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            elapsedRow
            Button(l10n.string("operation.cancel")) {
                analyze.cancel()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    /// The elapsed time of the running scan, ticked once a second. The
    /// timeline re-renders only this row, never the model.
    @ViewBuilder
    private var elapsedRow: some View {
        if let started = analyze.scanStartedAt {
            TimelineView(.periodic(from: started, by: 1)) { timeline in
                Text(l10n.string("analyze.elapsed",
                                 [elapsedText(from: started, to: timeline.date)]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func elapsedText(from: Date, to: Date) -> String {
        let seconds = max(0, Int(to.timeIntervalSince(from)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var errorPane: some View {
        // The system ContentUnavailableView (macos-components.md §8): the
        // text states what happened, the description explains how to fix it,
        // the confirm action (try again) sits on the right and the reset on
        // the left (§6.1 button order, §4.4).
        ContentUnavailableView {
            Label(failureText(analyze.failure ?? .generic),
                  systemImage: "exclamationmark.triangle")
                .multilineTextAlignment(.center)
        } description: {
            Text(failureHint(analyze.failure ?? .generic))
                .multilineTextAlignment(.center)
        } actions: {
            Button(l10n.string("analyze.anotherLocation")) {
                analyze.reset()
            }
            Button(l10n.string("operation.tryAgain")) {
                analyze.load(path: analyze.lastAttemptedPath ?? NSHomeDirectory())
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The explanation of a failed scan (§8: explain how to fix it, never
    /// blame). Each failure carries its own next step.
    private func failureHint(_ failure: AnalyzeFailure) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("analyze.error.unavailableHint")
        case .timedOut:
            return l10n.string("analyze.error.timedOutHint")
        default:
            return l10n.string("analyze.error.hint")
        }
    }

    // MARK: Main content

    private var contentScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                if analyze.isLoading {
                    scanningBanner
                }
                if analyze.phase == .failed, let failure = analyze.failure {
                    failureBanner(failure)
                }
                if let directory = analyze.directory, directory.scanStatus == .partial {
                    Text(l10n.string("analyze.partialHint"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let directory = analyze.directory, directory.entries.isEmpty {
                    // An empty result of a partial or unavailable scan is not
                    // emptiness: nothing could be read here.
                    if directory.scanStatus == .complete {
                        EmptyStatePane(symbolName: "tray",
                                       title: l10n.string("analyze.emptyTitle"),
                                       description: l10n.string("analyze.empty"),
                                       actionLabel: l10n.string("analyze.rescan")) {
                            // Explicit: bypasses the visited-directory cache.
                            analyze.rescan()
                        }
                    } else {
                        noAccessPane
                    }
                } else if let directory = analyze.directory,
                          directory.entries.allSatisfy({ measurableSize($0) == nil }) {
                    // Not emptiness: nothing here could be measured, but the
                    // unmeasured folders stay reachable through Open.
                    VStack(spacing: 10) {
                        noAccessPane
                        unsizedFoldersSection
                    }
                } else {
                    treemapSection
                    selectionBar
                    largestSection
                    unsizedFoldersSection
                }
                if let error = analyze.trashError {
                    trashBanner(error)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
    }

    // MARK: Header

    /// The breadcrumbs navigate the treemap; the section name is the window
    /// title and the rescan/cancel actions live in the toolbar.
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            breadcrumbs
            HStack(spacing: 8) {
                if let directory = analyze.directory {
                    // A known zero total is a measurement ("0 B"); only a
                    // missing total says unknown. The total keeps the
                    // directory's status for its `+` marker.
                    if let total = directory.totalSize {
                        Text(l10n.string("analyze.total",
                                         [bytes(Int64(clamping: total))
                                          + (directory.scanStatus == .partial ? " +" : "")]))
                            .font(.callout)
                            .monospacedDigit()
                    } else {
                        Text(l10n.string("analyze.total",
                                         [l10n.string("analyze.sizeUnknown")]))
                            .font(.callout)
                            .monospacedDigit()
                    }
                    if directory.overview {
                        Label(l10n.string("analyze.overview"), systemImage: "globe")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if directory.scanStatus == .partial {
                        Label(l10n.string("analyze.partial"),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.warningText)
                    }
                }
                Spacer()
            }
        }
    }

    /// The breadcrumbs: every segment that leads somewhere is secondary
    /// meta, and the component the pane shows is Body semibold — the one
    /// element of the line that is not a link (hig42-design typography
    /// §1.3: hierarchy by weight and colour, not by size games).
    private var breadcrumbs: some View {
        HStack(spacing: 4) {
            Button {
                analyze.goTo(index: 0)
            } label: {
                Text("/")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(l10n.string("analyze.root"))
            .disabled(analyze.isLoading)

            ForEach(Array(analyze.pathComponents.enumerated()), id: \.offset) { index, component in
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                if index == analyze.pathComponents.count - 1 {
                    Text(component)
                        .font(.body)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Button(component) {
                        analyze.goTo(index: index + 1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .disabled(analyze.isLoading)
                }
            }
        }
        .font(.callout)
    }

    private var scanningBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(l10n.string("analyze.scanning", [analyze.scanningPath ?? ""]))
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            // The elapsed readout and the cancel stay next to the running
            // scan even while the loaded directory keeps being shown (§8).
            if let started = analyze.scanStartedAt {
                TimelineView(.periodic(from: started, by: 1)) { timeline in
                    Text(elapsedText(from: started, to: timeline.date))
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            Spacer()
            Button(l10n.string("operation.cancel")) {
                analyze.cancel()
            }
            .controlSize(.small)
        }
        .foregroundStyle(.secondary)
    }

    private func failureBanner(_ failure: AnalyzeFailure) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color.warningText)
            Text(failureText(failure))
                .font(.caption)
            Spacer()
            Button(l10n.string("operation.tryAgain")) {
                analyze.load(path: analyze.lastAttemptedPath ?? analyze.currentPath)
            }
            .controlSize(.small)
        }
    }

    private func failureText(_ failure: AnalyzeFailure) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("analyze.error.unavailable")
        case .timedOut:
            return l10n.string("analyze.error.timedOut")
        case .failed(let detail):
            return detail.isEmpty
                ? l10n.string("analyze.error")
                : l10n.string("analyze.error.failed", [detail])
        case .parse:
            return l10n.string("analyze.error.parse")
        case .launch(let detail):
            return l10n.string("analyze.error.launch", [detail])
        case .generic:
            return l10n.string("analyze.error")
        }
    }

    // MARK: Treemap

    /// The entries the treemap draws: the 60 largest measurable entries,
    /// deterministically ordered. Unknown sizes and unreadable items carry no
    /// area and never enter the map.
    private var mappedEntries: [AnalyzeEntry] {
        guard let directory = analyze.directory else { return [] }
        return directory.entries
            .filter { measurableSize($0) != nil }
            .sorted { lhs, rhs in
                let a = measurableSize(lhs) ?? 0
                let b = measurableSize(rhs) ?? 0
                return a != b ? a > b : lhs.path < rhs.path
            }
            .prefix(60)
            .map { $0 }
    }

    private var treemapSection: some View {
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            // Every mapped entry is measurable by construction, so the index
            // of each size stays the index of its tile.
            let sizes = mappedEntries.map { Double(measurableSize($0) ?? 0) }
            let tiles = TreemapLayout.squarify(sizes: sizes, in: bounds)
            Canvas { context, _ in
                draw(context: context, tiles: tiles)
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                handleTap(on: tiles, at: location)
            }
            .contextMenu {
                if let entry = selectedEntry {
                    entryMenu(entry)
                }
            }
            .accessibilityLabel(l10n.string("analyze.treemapLabel"))
        }
        .frame(height: 300)
        .background(palette(for: colorScheme).background,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func draw(context: GraphicsContext, tiles: [TreemapTile]) {
        let palette = palette(for: colorScheme)
        let entries = mappedEntries
        for tile in tiles {
            guard tile.itemIndex < entries.count else { continue }
            let entry = entries[tile.itemIndex]
            let fill: Color
            let shade: Color
            if entry.isDir {
                fill = palette.directory
                shade = palette.directoryShade
            } else if entry.insight {
                fill = palette.insight
                shade = palette.insightShade
            } else {
                fill = palette.file
                shade = palette.fileShade
            }
            let selected = entry.path == analyze.selectedPath
            // A vertical shade instead of one flat fill: a tile that
            // dominates the map keeps a readable surface, and the darker
            // bottom only improves the white label's contrast
            // (hig42-design charts-live-data §4.1: separate adjacent blocks,
            // round-5 finding: the dominant object was one flat colour).
            context.fill(
                Path(tile.rect),
                with: .linearGradient(Gradient(colors: [fill, shade]),
                                      startPoint: CGPoint(x: tile.rect.midX,
                                                          y: tile.rect.minY),
                                      endPoint: CGPoint(x: tile.rect.midX,
                                                        y: tile.rect.maxY)))
            context.stroke(
                Path(tile.rect.insetBy(dx: 0.75, dy: 0.75)),
                with: .color(selected ? palette.selectedStroke : palette.stroke),
                lineWidth: selected ? 2.5 : 0.75
            )
            if tile.rect.width > 64, tile.rect.height > 20 {
                let label = Text(entry.name)
                    .font(.caption2)
                    .foregroundStyle(palette.label)
                // Centered inside the tile; the clip keeps long names inside.
                let resolved = context.resolve(label)
                context.drawLayer { layer in
                    layer.clip(to: Path(tile.rect.insetBy(dx: 3, dy: 3)))
                    layer.draw(resolved, at: CGPoint(x: tile.rect.midX, y: tile.rect.midY),
                               anchor: .center)
                }
            }
        }
    }

    private func handleTap(on tiles: [TreemapTile], at location: CGPoint) {
        guard !analyze.isLoading else { return }
        // Reverse draw order: the tile drawn last wins, and the half-point
        // inflation makes shared borders belong to a tile.
        guard let tile = tiles.reversed().first(where: {
            $0.rect.insetBy(dx: -0.5, dy: -0.5).contains(location)
        }),
            tile.itemIndex < mappedEntries.count
        else { return }
        let entry = mappedEntries[tile.itemIndex]
        analyze.select(entry.path)
        if entry.isDir {
            analyze.open(entry)
        }
    }

    /// Treemap colours per theme: directories, plain files and insight entries
    /// stay distinguishable on both backgrounds, and the selection ring uses a
    /// contrasting accent.
    private func palette(for scheme: ColorScheme) -> TreemapPalette {
        switch scheme {
        case .dark:
            return TreemapPalette(
                directory: TreemapTokens.darkDirectory,
                directoryShade: TreemapTokens.darkDirectoryShade,
                file: TreemapTokens.darkFile,
                fileShade: TreemapTokens.darkFileShade,
                insight: TreemapTokens.darkInsight,
                insightShade: TreemapTokens.darkInsightShade,
                selectedStroke: TreemapTokens.selectedStroke,
                stroke: TreemapTokens.darkStroke,
                label: TreemapTokens.label,
                background: TreemapTokens.darkBackground)
        default:
            return TreemapPalette(
                directory: TreemapTokens.lightDirectory,
                directoryShade: TreemapTokens.lightDirectoryShade,
                file: TreemapTokens.lightFile,
                fileShade: TreemapTokens.lightFileShade,
                insight: TreemapTokens.lightInsight,
                insightShade: TreemapTokens.lightInsightShade,
                selectedStroke: TreemapTokens.selectedStroke,
                stroke: TreemapTokens.lightStroke,
                label: TreemapTokens.label,
                background: TreemapTokens.lightBackground)
        }
    }

    /// The treemap colour tokens — named, with their source version (hig42-
    /// design color-materials.md; the values were checked against the macOS 27
    /// system colours and the WCAG contrast formula, see
    /// build/contrast-check.py). Every tile fill keeps the white caption2
    /// labels at ≥ 4.5:1 and stays ≥ 3:1 against the map background; the
    /// selection stroke keeps ≥ 3:1 against every fill. Measured ranges —
    /// light: labels 5.2–6.3, fills-vs-map 4.4–5.3, stroke 3.3–4.0;
    /// dark: labels 4.9–5.1, fills-vs-map 3.1–3.3, stroke 3.1–3.2.
    private enum TreemapTokens {
        // Dark appearance.
        static let darkDirectory = Color(red: 0.25, green: 0.44, blue: 0.66)
        static let darkFile = Color(red: 0.31, green: 0.48, blue: 0.38)
        static let darkInsight = Color(red: 0.50, green: 0.38, blue: 0.62)
        static let darkBackground = Color(red: 0.13, green: 0.13, blue: 0.14)
        static let darkStroke = Color.white.opacity(0.28)
        // Light appearance.
        static let lightDirectory = Color(red: 0.24, green: 0.42, blue: 0.64)
        static let lightFile = Color(red: 0.30, green: 0.46, blue: 0.36)
        static let lightInsight = Color(red: 0.44, green: 0.33, blue: 0.55)
        static let lightBackground = Color(red: 0.92, green: 0.92, blue: 0.93)
        static let lightStroke = Color.black.opacity(0.22)
        // The shaded lower end of each tile's vertical gradient: 78% of the
        // fill's own components, so the hue identity survives and the white
        // label keeps or gains contrast on the darker half.
        static let darkDirectoryShade = Color(red: 0.195, green: 0.343, blue: 0.515)
        static let darkFileShade = Color(red: 0.242, green: 0.374, blue: 0.296)
        static let darkInsightShade = Color(red: 0.39, green: 0.296, blue: 0.484)
        static let lightDirectoryShade = Color(red: 0.187, green: 0.328, blue: 0.499)
        static let lightFileShade = Color(red: 0.234, green: 0.359, blue: 0.281)
        static let lightInsightShade = Color(red: 0.343, green: 0.257, blue: 0.429)
        /// The selection ring: gold in both appearances — ≥ 3:1 against every
        /// tile fill, and distinct from the default separator by width
        /// (2.5pt against 0.75pt) as well as colour.
        static let selectedStroke = Color(red: 0.98, green: 0.78, blue: 0.30)
        /// Tile labels: white on every fill (≥ 4.5:1 in both appearances).
        static let label = Color.white
    }

    private struct TreemapPalette {
        let directory: Color
        let directoryShade: Color
        let file: Color
        let fileShade: Color
        let insight: Color
        let insightShade: Color
        let selectedStroke: Color
        let stroke: Color
        let label: Color
        let background: Color
    }

    // MARK: Selection and actions

    private var selectedEntry: AnalyzeEntry? {
        guard let selectedPath = analyze.selectedPath,
              let directory = analyze.directory else { return nil }
        return directory.entries.first { $0.path == selectedPath }
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            if let entry = selectedEntry {
                Image(systemName: entry.isDir ? "folder" : "doc")
                    .foregroundStyle(.secondary)
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(sizeText(entry))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button(l10n.string("analyze.showInFinder")) {
                    showInFinder(entry)
                }
                .controlSize(.small)
                Button(l10n.string("analyze.quickLook")) {
                    quickLook(entry)
                }
                .controlSize(.small)
                Button(l10n.string("analyze.moveToTrash")) {
                    analyze.requestTrash(entry)
                }
                .controlSize(.small)
                .disabled(analyze.isLoading || entry.scanStatus == .unavailable)
            } else {
                Text(l10n.string("analyze.pickHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func entryMenu(_ entry: AnalyzeEntry) -> some View {
        if entry.isDir {
            Button(l10n.string("analyze.open")) {
                analyze.open(entry)
            }
        }
        Button(l10n.string("analyze.showInFinder")) {
            showInFinder(entry)
        }
        Button(l10n.string("analyze.quickLook")) {
            quickLook(entry)
        }
        Divider()
        Button(l10n.string("analyze.moveToTrash"), role: .destructive) {
            analyze.requestTrash(entry)
        }
        .disabled(analyze.isLoading || entry.scanStatus == .unavailable)
    }

    private func showInFinder(_ entry: AnalyzeEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
    }

    private func quickLook(_ entry: AnalyzeEntry) {
        NSApp.activate(ignoringOtherApps: true)
        QuickLookPresenter.shared.present(URL(fileURLWithPath: entry.path))
    }

    // MARK: Largest entries

    private var topEntries: [AnalyzeEntry] {
        guard let directory = analyze.directory else { return [] }
        return directory.entries
            .filter { measurableSize($0) != nil }
            .sorted { lhs, rhs in
                let a = measurableSize(lhs) ?? 0
                let b = measurableSize(rhs) ?? 0
                return a != b ? a > b : lhs.path < rhs.path
            }
            .prefix(10)
            .map { $0 }
    }

    /// Directories the map cannot show (unreadable, unknown or zero size):
    /// they stay reachable through an explicit Open action instead of a tile.
    private var unsizedFolders: [AnalyzeEntry] {
        guard let directory = analyze.directory else { return [] }
        return directory.entries
            .filter { AnalyzeModel.isInUnmeasuredFolderSection($0) }
            .sorted { $0.path < $1.path }
            .prefix(10)
            .map { $0 }
    }

    private var largestSection: some View {
        let entries = topEntries
        return VStack(alignment: .leading, spacing: 6) {
            if !entries.isEmpty {
                Text(l10n.string("analyze.largest"))
                    .font(.headline)
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(entries, id: \.path) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
    }

    private var unsizedFoldersSection: some View {
        let folders = unsizedFolders
        return VStack(alignment: .leading, spacing: 6) {
            if !folders.isEmpty {
                Text(l10n.string("analyze.unsizedFolders"))
                    .font(.headline)
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(folders, id: \.path) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: AnalyzeEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isDir ? "folder" : "doc")
                .foregroundStyle(.secondary)
            Text(entry.name)
                .font(.body)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(percentText(entry))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 56, alignment: .trailing)
            Text(sizeText(entry))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 84, alignment: .trailing)
            if entry.isDir {
                Button(l10n.string("analyze.open")) {
                    analyze.open(entry)
                }
                .controlSize(.small)
            }
        }
        .font(.caption)
        .padding(.vertical, 8)
        // The padded row is the tap target: it keeps the 28pt hit minimum.
        .contentShape(Rectangle())
        .onTapGesture {
            analyze.select(entry.path)
        }
        .contextMenu {
            entryMenu(entry)
        }
    }

    // MARK: Sizes and shares

    /// The size when it is a real measurement; the rule lives with the model
    /// so the checks exercise the same code the views render.
    private func measurableSize(_ entry: AnalyzeEntry) -> Int64? {
        AnalyzeModel.measurableSize(of: entry)
    }

    /// Share of the whole directory; the denominator is the largest of the
    /// known total, the sum of the measured entries and 1, so a share of a
    /// partial scan never exceeds 100%.
    private var totalDenominator: Double {
        guard let directory = analyze.directory else { return 1 }
        return AnalyzeModel.percentageDenominator(totalSize: directory.totalSize,
                                                  entries: directory.entries)
    }

    private func percentText(_ entry: AnalyzeEntry) -> String {
        guard let percent = AnalyzeModel.percent(of: entry,
                                                 denominator: totalDenominator) else {
            return "—"
        }
        return String(format: "%.1f%%", percent)
    }

    /// Unknown sizes say so; an entry whose own scan was partial underestimates,
    /// so its measured size carries a `+` marker.
    private func sizeText(_ entry: AnalyzeEntry) -> String {
        guard let size = measurableSize(entry) else {
            return l10n.string("analyze.sizeUnknown")
        }
        let text = bytes(Int64(clamping: size))
        return AnalyzeModel.isUnderestimate(entry) ? text + " +" : text
    }

    // MARK: Panes

    private var noAccessPane: some View {
        ContentUnavailableView {
            Label(l10n.string("analyze.noAccess"), systemImage: "lock.open.triangle")
                .multilineTextAlignment(.center)
        } description: {
            if let directory = analyze.directory, directory.scanStatus == .partial {
                Text(l10n.string("analyze.partialHint"))
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func trashBanner(_ failure: AnalyzeTrashFailure) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "trash.slash")
                .foregroundStyle(Color.warningText)
            Text(trashFailureText(failure))
                .font(.caption)
            Spacer()
            Button(l10n.string("operation.close")) {
                analyze.dismissTrashError()
            }
            .controlSize(.small)
        }
    }

    private func trashFailureText(_ failure: AnalyzeTrashFailure) -> String {
        switch failure {
        case .stale:
            return l10n.string("analyze.trash.stale")
        case .notChild:
            return l10n.string("analyze.trash.notChild")
        case .protectedRoot:
            return l10n.string("analyze.trash.protected")
        case .symlink:
            return l10n.string("analyze.trash.symlink")
        case .changed:
            return l10n.string("analyze.trash.changed")
        case .failed(let detail):
            return detail.isEmpty
                ? l10n.string("analyze.error")
                : l10n.string("analyze.trash.failed", [detail])
        }
    }

    // MARK: Formatting

    private func bytes(_ value: Int64) -> String {
        localizedByteCount(value)
    }
}

/// Programmatic Quick Look: a shared panel driven by a one-item data source.
/// Not main-actor isolated: the panel calls the data source on the main
/// thread, and `present` is only invoked from the main actor.
private final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource {
    static let shared = QuickLookPresenter()
    private var items: [QuickLookFileItem] = []

    func present(_ url: URL) {
        items = [QuickLookFileItem(url)]
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int {
        items.count
    }

    func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        items[index]
    }
}

/// A file URL presented as a Quick Look preview item.
private final class QuickLookFileItem: NSObject, QLPreviewItem {
    private let url: URL

    init(_ url: URL) {
        self.url = url
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { url.lastPathComponent }
}
