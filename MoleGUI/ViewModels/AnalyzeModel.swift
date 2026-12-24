import AppKit
import Foundation

/// Why an analyze scan could not produce a directory. The interface localizes
/// these; `detail` carries the CLI's own (ANSI-free) text when there is one.
enum AnalyzeFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case parse
    case launch(String)
    case generic
}

/// Lifecycle of the Analyze pane.
enum AnalyzePhase: Equatable {
    /// Nothing scanned yet; the interface offers quick locations.
    case idle
    case loading
    case loaded
    case failed
}

/// The scan bound of the directory being scanned. A standard location keeps
/// the short bound — a home or a Finder library scans fast — while a
/// user-chosen path (a whole volume, a deep home) gets the long one, because
/// a single-level scan of it can legitimately run for minutes. The seconds
/// mirror the core's bounds: `SCAN_TIMEOUT_SECS` is the default and the
/// chosen-path bound; the core's `scan` carries the choice per call.
enum AnalyzeScanProfile: Equatable {
    case standard
    case chosen

    var timeoutSeconds: UInt32 {
        switch self {
        case .standard:
            return 180
        case .chosen:
            return 600
        }
    }
}

/// One cached scan of a visited directory (B4): the level's result, the
/// generation it was produced under and when it was stored (the eviction
/// order when the cache bound is reached).
struct AnalyzeCachedScan {
    let result: AnalyzeDirectory
    let generation: Int
    let storedAt: Date
}

/// A pending trash confirmation, bound to the scan that produced the entry.
/// The model re-validates it before anything is moved, so a stale or forged
/// token cannot trash the wrong object.
struct AnalyzeTrashRequest {
    let entry: AnalyzeEntry
    /// The path of the loaded directory at request time.
    let directoryPath: String
    let generation: Int
    /// The object's filesystem identity at request time; the confirmation
    /// re-reads it and refuses to move a replaced object.
    let fileIdentity: Data?
}

/// Why a trash operation stopped short of moving the object. Kept apart from
/// the scan state so a successful rescan cannot erase it.
enum AnalyzeTrashFailure: Equatable {
    /// The request no longer describes the loaded directory.
    case stale
    /// The entry is no longer a direct child of the loaded directory.
    case notChild
    /// A protected system root or one of its descendants.
    case protectedRoot
    /// A symbolic link; the Trash move applies to regular objects only.
    case symlink
    /// The object changed since the scan (missing, type or size mismatch).
    case changed
    case failed(detail: String)
}

/// Drives the Analyze section: one `mo analyze --json PATH` scan per level,
/// breadcrumbs for navigation, and the system Trash as the only removal path.
///
/// The CLI reports a single level per invocation and gives no progress, so the
/// model scans one level per click, cancels the child when a scan is
/// superseded or cancelled, and discards stale results by generation. The Rust
/// `AnalyzeScanner` owns the child process; this model only mirrors its state.
@MainActor
final class AnalyzeModel: ObservableObject {
    @Published private(set) var phase: AnalyzePhase = .idle
    /// The last successful scan result. Kept visible while a new level loads so
    /// a cancelled drill-down can fall back to it.
    @Published private(set) var directory: AnalyzeDirectory?
    @Published private(set) var failure: AnalyzeFailure?
    /// Breadcrumb components of `directory.path`; empty means the root.
    @Published private(set) var pathComponents: [String] = []
    /// The path being scanned right now, or `nil` when idle.
    @Published private(set) var scanningPath: String?
    /// The path of the most recent load attempt, for the retry button.
    @Published private(set) var lastAttemptedPath: String?
    /// The scan bound of the directory currently shown, and of the next
    /// rescan: a drill-down inherits it, a fresh location choice replaces it.
    @Published private(set) var scanProfile: AnalyzeScanProfile = .standard
    /// The moment the running scan started, for the elapsed readout next to
    /// the progress indicator; `nil` when nothing is scanning.
    @Published private(set) var scanStartedAt: Date?
    /// The pending trash confirmation, cleared whenever the directory changes.
    @Published private(set) var pendingTrash: AnalyzeTrashRequest?
    /// The outcome of the last trash operation, separate from the scan state.
    @Published private(set) var trashError: AnalyzeTrashFailure?
    /// The selected treemap/list entry. It lives with the directory it
    /// describes, so every replacement of the shown directory clears it.
    @Published private(set) var selectedPath: String?

    private let scannerBox = ScannerBox()
    private var task: Task<Void, Never>?
    private var generation = 0
    /// The scans of the visited directories (B4): a return to a visited level
    /// shows the cached result instead of rescanning it — the CLI disk scan
    /// is the slow part of navigation. An explicit Rescan ignores the cache;
    /// a Trash move drops the affected directory (and its ancestors, whose
    /// subtree sizes changed) so the next visit is a fresh scan.
    private var cache: [String: AnalyzeCachedScan] = [:]
    /// The cache bound: far more than any breadcrumb trail, small enough to
    /// keep the last results of a browsing session.
    private static let cacheLimit = 64
    /// Test seam; production leaves it `nil` and the executable is detected.
    private var executableOverride: String?

    init() {
        // Cancel the running scan on quit so the Mole child is not orphaned.
        // `queue: nil` delivers the block synchronously during termination.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.cancelRunningScan()
        }
    }

    var isLoading: Bool { phase == .loading }
    var canGoUp: Bool { !pathComponents.isEmpty }

    /// The path the breadcrumbs and the directory shown correspond to.
    var currentPath: String {
        Self.joinedPath(pathComponents)
    }

    // MARK: Scanning

    /// Scan one directory level. Cancels any running scan first; a result that
    /// arrives after a newer load is discarded. The scan keeps the bound of
    /// the directory being scanned (`nil` profile).
    func load(path: String) {
        load(path: path, profile: nil, executableOverride: executableOverride)
    }

    /// Scan one directory level. `executableOverride` is a test seam; the
    /// production call leaves it `nil` and `MoleCLI` is detected.
    func load(path: String, executableOverride: String?) {
        load(path: path, profile: nil, executableOverride: executableOverride)
    }

    /// Scan one directory level under a chosen bound: a fresh location
    /// passes the profile its entry point deserves (a chosen path the long
    /// one); `nil` keeps the bound of the directory being scanned.
    func load(path: String, profile: AnalyzeScanProfile?) {
        load(path: path, profile: profile, executableOverride: executableOverride)
    }

    /// Scan one directory level. `executableOverride` is a test seam; the
    /// production call leaves it `nil` and `MoleCLI` is detected.
    ///
    /// A directory scanned earlier in this session comes from the cache —
    /// no CLI call — unless `force` is set (the explicit Rescan). The cached
    /// result still passes the generation guard of `adopt`, and the running
    /// scan is cancelled first, exactly like a fresh load.
    func load(path: String, profile: AnalyzeScanProfile?, executableOverride: String?,
              force: Bool = false) {
        if let executableOverride {
            self.executableOverride = executableOverride
        }
        let cacheKey = (path as NSString).standardizingPath
        if !force, let cached = cache[cacheKey] {
            generation += 1
            let generation = self.generation
            scannerBox.current?.cancel()
            task?.cancel()
            task = nil
            lastAttemptedPath = path
            if let profile {
                scanProfile = profile
            }
            pendingTrash = nil
            failure = nil
            scanningPath = nil
            scanStartedAt = nil
            adopt(generation: generation, result: cached.result)
            return
        }
        generation += 1
        let generation = self.generation
        scannerBox.current?.cancel()
        let scanner = AnalyzeScanner()
        scannerBox.set(scanner)
        lastAttemptedPath = path
        if let profile {
            scanProfile = profile
        }

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            task = nil
            scanningPath = nil
            scanStartedAt = nil
            failure = .unavailable
            phase = .failed
            return
        }

        // The breadcrumbs keep pointing at the shown directory until the new
        // scan succeeds; `scanningPath` names what is being scanned now.
        // A pending trash confirmation described the old directory.
        pendingTrash = nil
        failure = nil
        phase = .loading
        scanningPath = path
        scanStartedAt = Date()
        // The bound is read here, not inside the task: the scan runs under
        // the profile this load chose (or inherited).
        let timeoutSeconds = scanProfile.timeoutSeconds

        task = Task { [weak self] in
            do {
                let result = try await scanner.scan(executable: executable, path: path,
                                                    timeoutSecs: timeoutSeconds)
                try Task.checkCancellation()
                self?.adopt(generation: generation, result: result)
                self?.cacheResult(path: path, generation: generation, result: result)
            } catch is CancellationError {
                self?.finishCancelled(generation: generation)
            } catch let error as MoleError {
                guard let self else { return }
                if case .Cancelled = error {
                    self.finishCancelled(generation: generation)
                } else if Task.isCancelled {
                    // The task was cancelled while the failure was in flight;
                    // cancellation never surfaces as a failure.
                    self.finishCancelled(generation: generation)
                } else {
                    self.fail(generation: generation, failure: Self.failure(for: error))
                }
            } catch {
                guard let self else { return }
                guard !Task.isCancelled else {
                    self.finishCancelled(generation: generation)
                    return
                }
                self.fail(generation: generation, failure: .generic)
            }
        }
    }

    /// Cancel the running scan. The generation bumps so the old task can no
    /// longer publish, the child is killed, and the fallback state (the last
    /// successful directory or the start pane) is published right away.
    func cancel() {
        generation += 1
        scannerBox.current?.cancel()
        task?.cancel()
        scanningPath = nil
        scanStartedAt = nil
        failure = nil
        phase = directory != nil ? .loaded : .idle
    }

    /// Return to the start pane: everything is cleared and any scan is stopped.
    func reset() {
        generation += 1
        scannerBox.current?.cancel()
        task?.cancel()
        directory = nil
        pathComponents = []
        scanningPath = nil
        scanStartedAt = nil
        failure = nil
        lastAttemptedPath = nil
        pendingTrash = nil
        trashError = nil
        selectedPath = nil
        cache = [:]
        phase = .idle
    }

    // MARK: Navigation

    /// Enter a directory entry. Files are ignored here; the interface acts on
    /// them through Finder, Quick Look and the Trash.
    func open(_ entry: AnalyzeEntry) {
        guard entry.isDir else { return }
        load(path: entry.path)
    }

    /// Force a fresh scan of the directory being shown (the explicit Rescan):
    /// the cache is ignored and the CLI runs again.
    func rescan() {
        load(path: currentPath, profile: nil,
             executableOverride: executableOverride, force: true)
    }

    /// Go one level up. Disabled at the root.
    func goUp() {
        guard let parent = parentPath else { return }
        load(path: parent)
    }

    /// Jump to a breadcrumb: keep the first `index` path components.
    func goTo(index: Int) {
        guard index >= 0, index <= pathComponents.count else { return }
        load(path: Self.joinedPath(Array(pathComponents.prefix(index))))
    }

    private var parentPath: String? {
        guard !pathComponents.isEmpty else { return nil }
        return Self.joinedPath(Array(pathComponents.dropLast()))
    }

    static func joinedPath(_ components: [String]) -> String {
        components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    static func components(of path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    /// Select an entry of the shown directory; `nil` clears the selection.
    func select(_ path: String?) {
        selectedPath = path
    }

    // MARK: Trash

    /// Offer the entry for the Trash. Only a fully loaded directory offers
    /// the Trash, the entry must already be part of the shown directory, and
    /// an unavailable entry was never measured, so it is not trash material.
    /// The object's filesystem identity is captured here; the confirmation
    /// re-validates it before anything moves.
    func requestTrash(_ entry: AnalyzeEntry) {
        guard phase == .loaded,
              let loaded = directory,
              loaded.entries.contains(where: { $0.path == entry.path }),
              entry.scanStatus != .unavailable
        else {
            pendingTrash = nil
            return
        }
        pendingTrash = AnalyzeTrashRequest(entry: entry,
                                           directoryPath: loaded.path,
                                           generation: generation,
                                           fileIdentity: Self.fileIdentity(of: entry.path))
    }

    /// Confirm a pending request. The token must still match the loaded
    /// directory; the entry is then re-validated against the filesystem.
    func confirmTrash(token: AnalyzeTrashRequest) {
        guard phase == .loaded else {
            pendingTrash = nil
            return
        }
        guard let pending = pendingTrash,
              pending.generation == token.generation,
              pending.directoryPath == token.directoryPath,
              pending.entry.path == token.entry.path
        else {
            pendingTrash = nil
            return
        }
        pendingTrash = nil
        performTrash(token)
    }

    /// Leave the confirmation step without moving anything.
    func dismissTrash() {
        pendingTrash = nil
    }

    /// Acknowledge and clear the last trash outcome.
    func dismissTrashError() {
        trashError = nil
    }

    /// Move the entry to the system Trash — the only removal path in Analyze —
    /// after re-validating it, and rescan the loaded directory so the interface
    /// reflects the change. Nothing is ever deleted irreversibly and the
    /// rescan never falls back to `/`.
    private func performTrash(_ request: AnalyzeTrashRequest) {
        guard let loaded = directory,
              request.directoryPath == loaded.path,
              request.generation == generation
        else {
            trashError = .stale
            return
        }
        guard let target = Self.directChildPath(of: loaded.path, child: request.entry.path) else {
            trashError = .notChild
            return
        }
        guard let entry = loaded.entries.first(where: { $0.path == request.entry.path }) else {
            trashError = .stale
            return
        }
        guard !Self.isProtected(target) else {
            trashError = .protectedRoot
            return
        }

        // Re-check the object immediately before moving it.
        let url = URL(fileURLWithPath: target)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey,
                                         .fileSizeKey, .isSymbolicLinkKey,
                                         .fileResourceIdentifierKey]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            // The object disappeared: demand a fresh preview.
            trashError = .changed
            load(path: loaded.path, profile: nil,
                 executableOverride: executableOverride, force: true)
            return
        }
        guard values.isSymbolicLink != true else {
            trashError = .symlink
            return
        }
        // The object must still be the very one the preview measured: a
        // replaced file has a different identity even at the same path.
        guard let identity = request.fileIdentity,
              let current = values.fileResourceIdentifier as? Data,
              current == identity else {
            trashError = .changed
            load(path: loaded.path, profile: nil,
                 executableOverride: executableOverride, force: true)
            return
        }
        guard values.isDirectory == entry.isDir else {
            trashError = .changed
            load(path: loaded.path, profile: nil,
                 executableOverride: executableOverride, force: true)
            return
        }
        // A regular file must be verifiable: an unknown size on either side
        // is a rejection, not a skipped check. A directory entry carries its
        // subtree size, which the filesystem's own directory size does not
        // match, so only files are re-measured.
        if !entry.isDir {
            guard let size = entry.size, let measured = values.fileSize,
                  Int64(measured) == size else {
                trashError = .changed
                load(path: loaded.path, profile: nil,
                 executableOverride: executableOverride, force: true)
                return
            }
        }

        // Known limitation (TOCTOU): between this final check and the move
        // below another process could replace the object; the window is the
        // few microseconds of the system call and the review accepts it.
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            trashError = nil
            selectedPath = nil
            // The change invalidates this level and its ancestors (their
            // subtree sizes changed): the rescan is a forced one.
            invalidateCache(for: loaded.path)
            load(path: loaded.path, profile: nil,
                 executableOverride: executableOverride, force: true)
        } catch {
            trashError = .failed(detail: error.localizedDescription)
        }
    }

    /// The object's filesystem identity right now, or `nil` when it cannot be
    /// read. Stored in the trash token and compared again before the move.
    private static func fileIdentity(of path: String) -> Data? {
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey])
        // The SDK types the value as a coding existential; it is the file
        // ID Data at runtime.
        return values?.fileResourceIdentifier as? Data
    }

    /// The standardized path when `child` is a direct child of `directory`,
    /// otherwise `nil`. Nested paths and `..` escapes do not qualify.
    static func directChildPath(of directory: String, child: String) -> String? {
        let dir = (directory as NSString).standardizingPath
        let childPath = (child as NSString).standardizingPath
        let prefix = dir == "/" ? "/" : dir + "/"
        guard childPath.hasPrefix(prefix) else { return nil }
        let rest = String(childPath.dropFirst(prefix.count))
        guard !rest.isEmpty, !rest.contains("/") else { return nil }
        return childPath
    }

    /// The canonical form of a path: symlinks and firmlinks resolved, so
    /// spellings of the same location compare equal.
    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// Protected system roots and their descendants never move to the Trash.
    /// `/Users` stays open: the home directory must remain trashable.
    private static let protectedRoots: [String] = {
        let roots = ["/System", "/usr", "/bin", "/sbin", "/private", "/Library",
                     "/Applications", "/etc", "/var", "/tmp",
                     FileManager.default.homeDirectoryForCurrentUser
                         .appendingPathComponent(".Trash").path]
        // Canonicalize the roots themselves so a symlinked spelling of one
        // (for example /tmp versus /private/tmp) is protected as well.
        return roots.map(canonicalPath)
    }()

    /// The per-user temporary directory, canonically. It lives under the
    /// protected `/var`, but it is scratch space this app creates files in
    /// (the checks and the system Trash fixtures alike), so it stays
    /// trashable — the same reason `/Users` is not protected.
    private static let userTempDirectory: String = {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
        var path = temp.path
        while path.count > 1, path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        return path
    }()

    static func isProtected(_ path: String) -> Bool {
        let canonical = canonicalPath(path)
        if canonical == userTempDirectory
            || canonical.hasPrefix(userTempDirectory + "/") {
            return false
        }
        return protectedRoots.contains { root in
            canonical == root || canonical.hasPrefix(root + "/")
        }
    }

    // MARK: Sizes (pure functions, exercised by AnalyzeCheck)

    /// The size when it is a real measurement; unknown sizes and unreadable
    /// items carry none.
    static func measurableSize(of entry: AnalyzeEntry) -> Int64? {
        guard entry.scanStatus != .unavailable else { return nil }
        return entry.size
    }

    /// A directory the treemap cannot show: unreadable, without a measured
    /// size, or of zero size. These stay reachable through an explicit
    /// Open action instead of a tile.
    static func isInUnmeasuredFolderSection(_ entry: AnalyzeEntry) -> Bool {
        guard entry.isDir else { return false }
        let size = measurableSize(of: entry)
        return size == nil || size == 0
    }

    /// Denominator for the percentage column: the known total, the sum of
    /// the measured entries, or 1 — whichever is largest — so a share of a
    /// partial scan never exceeds 100%.
    static func percentageDenominator(totalSize: Int64?, entries: [AnalyzeEntry]) -> Double {
        var denominator = 1.0
        if let total = totalSize, total > 0 {
            denominator = Double(total)
        }
        let sum = entries.compactMap { measurableSize(of: $0) }
            .reduce(0.0) { $0 + Double($1) }
        return max(denominator, sum)
    }

    /// The share of the directory in percent, or `nil` when the entry has no
    /// measured size (the interface then shows an em dash).
    static func percent(of entry: AnalyzeEntry, denominator: Double) -> Double? {
        measurableSize(of: entry).map { Double($0) / denominator * 100 }
    }

    /// A partial entry underestimates its size, so measured sizes carry a
    /// `+` marker. The marker follows the entry's own status; the total line
    /// keeps using the directory's status.
    static func isUnderestimate(_ entry: AnalyzeEntry) -> Bool {
        entry.scanStatus == .partial
    }

    // MARK: Quick locations

    /// Standard places offered on the start pane: home, the Finder libraries
    /// and the Applications folder when present.
    func standardPlaces() -> [AnalyzePlace] {
        var places: [AnalyzePlace] = [
            AnalyzePlace(kind: .home, url: FileManager.default.homeDirectoryForCurrentUser)
        ]
        let kinds: [(FileManager.SearchPathDirectory, AnalyzePlace.Kind)] = [
            (.desktopDirectory, .desktop),
            (.documentDirectory, .documents),
            (.downloadsDirectory, .downloads),
        ]
        for (directory, kind) in kinds {
            if let url = FileManager.default.urls(for: directory, in: .userDomainMask).first {
                places.append(AnalyzePlace(kind: kind, url: url))
            }
        }
        let applications = URL(fileURLWithPath: "/Applications")
        if FileManager.default.fileExists(atPath: applications.path) {
            places.append(AnalyzePlace(kind: .applications, url: applications))
        }
        return places
    }

    /// Mounted external (removable or ejectable) volumes for quick navigation.
    func externalVolumes() -> [URL] {
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey,
                                         .volumeIsLocalKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys)) ?? []
        return urls
            .compactMap { url -> URL? in
                guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
                guard values.volumeIsLocal == true else { return nil }
                return (values.volumeIsRemovable == true || values.volumeIsEjectable == true)
                    ? url : nil
            }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    // MARK: Scan cache (B4)

    /// Store a successful scan under its requested path. Only a result the
    /// generation guard accepted reaches here; the oldest entry leaves when
    /// the bound is reached.
    private func cacheResult(path: String, generation: Int, result: AnalyzeDirectory) {
        guard generation == self.generation else { return }
        let key = (path as NSString).standardizingPath
        if cache.count >= Self.cacheLimit,
           let oldest = cache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            cache.removeValue(forKey: oldest)
        }
        cache[key] = AnalyzeCachedScan(result: result, generation: generation,
                                       storedAt: Date())
    }

    /// Drop the cached scans a change inside `path` invalidates: the directory
    /// itself and every ancestor whose subtree size it contributes to. The
    /// next visit rescans them; unrelated levels stay cached.
    private func invalidateCache(for path: String) {
        let changed = (path as NSString).standardizingPath
        cache = cache.filter { key, _ in
            let prefix = key == "/" ? "/" : key + "/"
            return changed != key && !changed.hasPrefix(prefix)
        }
    }

    // MARK: Internals

    /// Runs outside the main actor on app termination, so the live scanner
    /// handle is guarded here instead of being read from `@MainActor` state.
    nonisolated func cancelRunningScan() {
        scannerBox.current?.cancel()
    }

    // Internal (not private) so `AnalyzeCheck` can drive the generation guard
    // directly instead of racing the stub processes.
    func adopt(generation: Int, result: AnalyzeDirectory) {
        guard generation == self.generation else { return }
        directory = result
        pathComponents = Self.components(of: result.path)
        // The confirmation described the previous directory, and the
        // selection described an entry of it.
        pendingTrash = nil
        selectedPath = nil
        failure = nil
        scanningPath = nil
        scanStartedAt = nil
        phase = .loaded
    }

    func finishCancelled(generation: Int) {
        guard generation == self.generation else { return }
        scanningPath = nil
        scanStartedAt = nil
        failure = nil
        phase = directory != nil ? .loaded : .idle
    }

    func fail(generation: Int, failure: AnalyzeFailure) {
        guard generation == self.generation else { return }
        self.failure = failure
        scanningPath = nil
        scanStartedAt = nil
        // A failed rescan leaves the previous selection unverifiable.
        selectedPath = nil
        phase = .failed
    }

    private static func failure(for error: Error) -> AnalyzeFailure {
        guard let error = error as? MoleError else { return .generic }
        switch error {
        case .NotFound:
            return .unavailable
        case .TimedOut:
            return .timedOut
        case .Failed(_, let detail):
            return .failed(detail: detail)
        case .Parse:
            return .parse
        case .InvalidPath(let detail):
            return .failed(detail: detail)
        case .Launch(let detail):
            return .launch(detail)
        case .RelativePath, .Cancelled, .MissingVersion, .Storage,
             .ApplyDisabled, .StalePreview, .ExclusionNotInPreview:
            return .generic
        }
    }
}

/// A standard location offered on the start pane.
struct AnalyzePlace: Identifiable {
    enum Kind {
        case home
        case desktop
        case documents
        case downloads
        case applications
    }

    var id: String { url.path }
    let kind: Kind
    let url: URL
}

/// Lock-guarded holder for the live scanner so the termination observer can
/// cancel it without hopping through the main actor.
private final class ScannerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AnalyzeScanner?

    func set(_ scanner: AnalyzeScanner?) {
        lock.lock()
        value = scanner
        lock.unlock()
    }

    var current: AnalyzeScanner? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}