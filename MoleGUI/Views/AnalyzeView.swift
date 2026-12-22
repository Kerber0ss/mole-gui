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
        Group {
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

    private enum ContentState {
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

    private var startPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.string("analyze.start"))
                    .foregroundStyle(.secondary)
                ForEach(analyze.standardPlaces()) { place in
                    Button {
                        analyze.load(path: place.url.path)
                    } label: {
                        Label(placeName(place), systemImage: placeSymbol(place.kind))
                    }
                }
                let volumes = analyze.externalVolumes()
                if !volumes.isEmpty {
                    Divider().padding(.vertical, 4)
                    Text(l10n.string("analyze.volumes"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(volumes, id: \.path) { url in
                        Button {
                            analyze.load(path: url.path)
                        } label: {
                            Label(url.lastPathComponent, systemImage: "externaldrive")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private var loadingPane: some View {
        VStack(spacing: 10) {
            // Indeterminate: Mole reports no progress while it scans.
            ProgressView()
            Text(l10n.string("analyze.scanning", [analyze.scanningPath ?? ""]))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(l10n.string("operation.cancel")) {
                analyze.cancel()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var errorPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.orange)
            Text(failureText(analyze.failure ?? .generic))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button(l10n.string("operation.tryAgain")) {
                    analyze.load(path: analyze.lastAttemptedPath ?? NSHomeDirectory())
                }
                Button(l10n.string("analyze.anotherLocation")) {
                    analyze.reset()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func placeName(_ place: AnalyzePlace) -> String {
        switch place.kind {
        case .home: l10n.string("analyze.place.home")
        case .desktop: l10n.string("analyze.place.desktop")
        case .documents: l10n.string("analyze.place.documents")
        case .downloads: l10n.string("analyze.place.downloads")
        case .applications: l10n.string("analyze.place.applications")
        }
    }

    private func placeSymbol(_ kind: AnalyzePlace.Kind) -> String {
        switch kind {
        case .home: "house"
        case .desktop: "desktopcomputer"
        case .documents: "doc"
        case .downloads: "arrow.down.circle"
        case .applications: "square.grid.2x2"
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
                        EmptyStatePane(text: l10n.string("analyze.empty"), symbolName: "tray")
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
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                breadcrumbs
                Spacer()
                if analyze.isLoading {
                    Button(l10n.string("operation.cancel")) {
                        analyze.cancel()
                    }
                    .controlSize(.small)
                } else {
                    Button(l10n.string("analyze.rescan")) {
                        analyze.load(path: analyze.currentPath)
                    }
                    .controlSize(.small)
                    .disabled(analyze.directory == nil)
                }
            }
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
                    } else {
                        Text(l10n.string("analyze.total",
                                         [l10n.string("analyze.sizeUnknown")]))
                            .font(.callout)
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
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
            }
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 4) {
            Button {
                analyze.goTo(index: 0)
            } label: {
                Text("/")
                    .fontWeight(.semibold)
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
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Button(component) {
                        analyze.goTo(index: index + 1)
                    }
                    .buttonStyle(.plain)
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
            Spacer()
        }
        .foregroundStyle(.secondary)
    }

    private func failureBanner(_ failure: AnalyzeFailure) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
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
        .background(palette(for: colorScheme).background, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func draw(context: GraphicsContext, tiles: [TreemapTile]) {
        let palette = palette(for: colorScheme)
        let entries = mappedEntries
        for tile in tiles {
            guard tile.itemIndex < entries.count else { continue }
            let entry = entries[tile.itemIndex]
            let fill: Color
            if entry.isDir {
                fill = palette.directory
            } else if entry.insight {
                fill = palette.insight
            } else {
                fill = palette.file
            }
            let selected = entry.path == analyze.selectedPath
            context.fill(Path(tile.rect), with: .color(fill))
            context.stroke(
                Path(tile.rect.insetBy(dx: 0.75, dy: 0.75)),
                with: .color(selected ? palette.selectedStroke : palette.stroke),
                lineWidth: selected ? 2.5 : 0.75
            )
            if tile.rect.width > 64, tile.rect.height > 20 {
                let label = Text(entry.name)
                    .font(.system(size: 11, weight: .medium))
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
                directory: Color(red: 0.25, green: 0.47, blue: 0.72),
                file: Color(red: 0.36, green: 0.56, blue: 0.44),
                insight: Color(red: 0.55, green: 0.42, blue: 0.68),
                selectedStroke: Color(red: 0.98, green: 0.78, blue: 0.30),
                stroke: Color.white.opacity(0.28),
                label: .white,
                background: Color(red: 0.13, green: 0.13, blue: 0.14))
        default:
            return TreemapPalette(
                directory: Color(red: 0.36, green: 0.56, blue: 0.79),
                file: Color(red: 0.45, green: 0.62, blue: 0.50),
                insight: Color(red: 0.58, green: 0.45, blue: 0.70),
                selectedStroke: Color(red: 0.85, green: 0.52, blue: 0.10),
                stroke: Color.black.opacity(0.22),
                label: .white,
                background: Color(red: 0.92, green: 0.92, blue: 0.93))
        }
    }

    private struct TreemapPalette {
        let directory: Color
        let file: Color
        let insight: Color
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
                    .font(.subheadline.weight(.semibold))
                ForEach(entries, id: \.path) { entry in
                    entryRow(entry)
                }
            }
        }
    }

    private var unsizedFoldersSection: some View {
        let folders = unsizedFolders
        return VStack(alignment: .leading, spacing: 6) {
            if !folders.isEmpty {
                Text(l10n.string("analyze.unsizedFolders"))
                    .font(.subheadline.weight(.semibold))
                ForEach(folders, id: \.path) { entry in
                    entryRow(entry)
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
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(percentText(entry))
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
            Text(sizeText(entry))
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            if entry.isDir {
                Button(l10n.string("analyze.open")) {
                    analyze.open(entry)
                }
                .controlSize(.small)
            }
        }
        .font(.caption)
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
        VStack(spacing: 10) {
            Image(systemName: "lock.open.triangle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(l10n.string("analyze.noAccess"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let directory = analyze.directory, directory.scanStatus == .partial {
                Text(l10n.string("analyze.partialHint"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }

    private func trashBanner(_ failure: AnalyzeTrashFailure) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "trash.slash")
                .foregroundStyle(.orange)
            Text(trashFailureText(failure))
                .font(.caption)
            Spacer()
            Button(l10n.string("menu.quickScanClose")) {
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
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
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
