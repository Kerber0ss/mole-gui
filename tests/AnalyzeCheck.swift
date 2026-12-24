import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the Analyze stage without the real Mole CLI: the treemap layout
/// geometry (no overlaps, full coverage, deterministic order), the analyze
/// model against stubbed CLI scripts (success, typed error with ANSI-free
/// stderr, cancellation reaping the child, superseded scans, stale-result
/// guards, drill-down and go-up, the system Trash), fixture parsing through
/// the real Rust bridge, and the localization tables. Pass `--live` to
/// additionally exercise the real CLI on small directories.
///
/// The layout checks and the model checks never scan `/` or `~/Library` to
/// completion; the live cancellation check starts a long scan only to kill it.
@main
struct AnalyzeCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run, and a
        // timeout must not swallow the report through a lost buffer.
        setvbuf(stdout, nil, _IONBF, 0)
        guard CommandLine.arguments.count > 1 else {
            print("Usage: analyze-check <resources-directory> [--live]")
            exit(2)
        }
        let resourcePath = CommandLine.arguments[1]
        let live = CommandLine.arguments.contains("--live")
        try await runAllChecks(resourcePath: resourcePath, live: live)
        print("Analyze check passed: treemap layout, model against stubs "
            + "(success, error, cancellation, supersede, stale guards, drill-down, "
            + "trash), Rust bridge fixtures, localization"
            + "\(live ? ", live CLI" : "").")
    }

    @MainActor
    private static func runAllChecks(resourcePath: String, live: Bool) async throws {
        try await labeled("layout geometry") { try checkLayoutGeometry() }
        try await labeled("layout determinism") { try checkLayoutDeterminism() }
        try await labeled("model load success") {
            try await checkModelLoadSuccess(resourcePath: resourcePath)
        }
        try await labeled("model error and ANSI") { try await checkModelErrorANSI() }
        try await labeled("model cancel reaps child") { try await checkModelCancel() }
        try await labeled("cancel races a failing stub") {
            try await checkCancelRaceWithFailure()
        }
        try await labeled("model supersede kills old child") { try await checkModelSupersede() }
        try await labeled("stale result guards") { try await checkStaleResultGuards() }
        try await labeled("drill down and go up") { try await checkDrillDownAndUp() }
        try await labeled("visited directory cache") {
            try await checkVisitedDirectoryCache()
        }
        try await labeled("root uses machine overview") {
            try await checkRootUsesOverview()
        }
        try await labeled("zero-size folder opens") { try await checkZeroSizeFolderOpens() }
        try await labeled("trash safety") { try await checkTrashSafety() }
        try await labeled("stale trash request cleared") { try await checkStaleTrashRequest() }
        try await labeled("trash gates") { try await checkTrashGates() }
        try await labeled("size helpers") { try checkSizeHelpers() }
        try await labeled("bridge fixture parsing") { try await checkBridgeFixtures(resourcePath: resourcePath) }
        try await labeled("scan timeout bound") { try await checkTimeoutBound() }
        try await labeled("localization") { try checkLocalizationTables(resourcePath: resourcePath) }
        if live {
            try await labeled("live scan, drill and go up") { try await checkLiveScanDrillUp() }
            try await labeled("live cancel leaves no mo") { try await checkLiveCancel() }
            try await labeled("live missing path") { try await checkLiveMissingPath() }
            try await labeled("live cycles and locked folders") {
                try await checkLiveCyclesAndLocked()
            }
            try await labeled("live trash") { try await checkLiveTrash() }
        }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("analyze-check: \(name) ok")
        } catch {
            print("analyze-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Treemap layout

    /// Rectangles must not overlap, must cover the bounds within tolerance,
    /// must stay proportional to the weights, and non-positive sizes must
    /// produce no tile.
    private static func checkLayoutGeometry() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        let sizes = [37.0, 12.0, 9.0, 25.0, 3.0, 45.0, 7.0, 1.0,
                     30.0, 2.0, 18.0, 5.0, 0.0, -4.0, 6.0]
        let tiles = TreemapLayout.squarify(sizes: sizes, in: bounds)

        let positiveIndices = Set(sizes.enumerated().filter { $0.element > 0 }.map(\.offset))
        try require(tiles.count == positiveIndices.count,
                    "13 positive sizes must produce 13 tiles, got \(tiles.count)")
        try require(Set(tiles.map(\.itemIndex)) == positiveIndices,
                    "tiles must map back to the positive indices")
        try require(tiles.map(\.itemIndex) == tiles.map(\.itemIndex).sorted(),
                    "tiles must be returned sorted by item index")

        let padded = bounds.insetBy(dx: -0.01, dy: -0.01)
        for tile in tiles {
            try require(padded.contains(tile.rect),
                        "tile \(tile.itemIndex) escapes the bounds")
        }

        let boundsArea = Double(bounds.width) * Double(bounds.height)
        for i in 0..<tiles.count {
            for j in (i + 1)..<tiles.count {
                let overlap = tiles[i].rect.intersection(tiles[j].rect)
                try require(overlap.width < 1e-9 || overlap.height < 1e-9,
                            "tiles \(tiles[i].itemIndex) and \(tiles[j].itemIndex) overlap")
            }
        }

        let area = tiles.reduce(0.0) { $0 + Double($1.rect.width) * Double($1.rect.height) }
        try require(abs(area - boundsArea) <= boundsArea * 0.005,
                    "tile areas sum to \(area), expected about \(boundsArea)")

        let total = sizes.filter { $0 > 0 }.reduce(0, +)
        for tile in tiles {
            let expected = boundsArea * sizes[tile.itemIndex] / total
            let actual = Double(tile.rect.width) * Double(tile.rect.height)
            try require(abs(actual - expected) <= max(expected * 0.01, 1e-6),
                        "tile \(tile.itemIndex) area \(actual) is off from \(expected)")
        }

        try require(TreemapLayout.squarify(sizes: [], in: bounds).isEmpty,
                    "empty input must produce no tiles")
        try require(TreemapLayout.squarify(sizes: [1, 2], in: .zero).isEmpty,
                    "zero bounds must produce no tiles")
        try require(TreemapLayout.squarify(sizes: [0, 0], in: bounds).isEmpty,
                    "non-positive sizes must produce no tiles")
    }

    /// The same input must always produce the same layout, ties must break by
    /// input index, and permuting distinct-sized input must not move items.
    private static func checkLayoutDeterminism() throws {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 320)

        let sizes = [40.0, 40.0, 17.0, 3.0, 88.0, 40.0]
        let first = TreemapLayout.squarify(sizes: sizes, in: bounds)
        let second = TreemapLayout.squarify(sizes: sizes, in: bounds)
        try require(first.count == second.count, "tile counts must match")
        for (a, b) in zip(first, second) {
            try require(a.itemIndex == b.itemIndex && a.rect == b.rect,
                        "the same input must produce the same layout")
        }

        let tied = TreemapLayout.squarify(sizes: [5, 5, 5], in: bounds)
        try require(tied.count == 3 && tied.map(\.itemIndex) == [0, 1, 2],
                    "equal weights must keep the input order")
        // Equal sizes must produce equal, disjoint, real rectangles — not just
        // an index order.
        let boundsArea = Double(bounds.width) * Double(bounds.height)
        for tile in tied {
            let area = Double(tile.rect.width) * Double(tile.rect.height)
            try require(abs(area - boundsArea / 3) <= boundsArea * 0.01,
                        "equal weights must split the area in three, got \(area)")
        }
        for i in 0..<tied.count {
            for j in (i + 1)..<tied.count {
                try require(tied[i].rect != tied[j].rect,
                            "equal tiles must occupy distinct rectangles")
                let overlap = tied[i].rect.intersection(tied[j].rect)
                try require(overlap.width < 1e-9 || overlap.height < 1e-9,
                            "equal tiles must not overlap")
            }
        }
        let tiedAgain = TreemapLayout.squarify(sizes: [5, 5, 5], in: bounds)
        for (a, b) in zip(tied, tiedAgain) {
            try require(a.rect == b.rect, "the equal-size layout must be deterministic")
        }

        let distinct = [9.0, 4.0, 7.0, 2.0, 5.0, 1.0, 8.0, 3.0, 6.0]
        let original = TreemapLayout.squarify(sizes: distinct, in: bounds)
        let permutation = [4, 0, 8, 2, 6, 1, 7, 3, 5]
        let permutedSizes = permutation.map { distinct[$0] }
        let permuted = TreemapLayout.squarify(sizes: permutedSizes, in: bounds)
        try require(permuted.count == original.count, "permutation must keep the tile count")
        for tile in permuted {
            let value = permutedSizes[tile.itemIndex]
            guard let originalIndex = distinct.firstIndex(of: value) else {
                throw CheckFailure(description: "unknown value \(value)")
            }
            let originalTile = try require(
                original.first { $0.itemIndex == originalIndex },
                "the original layout must have a tile for \(value)")
            try require(tile.rect == originalTile.rect,
                        "permuting the input must not move the item \(value)")
        }
    }

    // MARK: Model against stubs

    /// A stubbed successful scan must publish a loaded directory with the
    /// breadcrumb components of its path.
    @MainActor
    private static func checkModelLoadSuccess(resourcePath: String) async throws {
        let fixture = try Fixture(name: "load")
        defer { fixture.cleanup() }
        let script = try fixture.script(
            named: "mo-ok",
            body: Fixture.analyzeLine(1, of: "analyze.jsonl",
                                      fixtures: fixturesDirectory(resourcePath: resourcePath))
        )
        let model = AnalyzeModel()
        model.load(path: "/Users/example/Папка A", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded ? true : nil
        }
        guard let directory = model.directory else {
            throw CheckFailure(description: "The loaded directory is nil")
        }
        try require(directory.path == "/Users/example/Папка A", "path: \(directory.path)")
        try require(directory.scanStatus == .complete, "the fixture is complete")
        try require(directory.totalSize == 4096, "totalSize: \(String(directory.totalSize ?? 0))")
        try require(directory.durationMs == 101, "durationMs")
        try require(directory.entries.count == 1, "one entry expected")
        let entry = directory.entries[0]
        try require(entry.name == "file.txt", "entry name: \(entry.name)")
        try require(entry.size == 4096, "entry size")
        try require(!entry.isDir, "the fixture entry is a file")
        try require(entry.scanStatus == .complete, "entry status")
        try require(entry.lastAccess == "2026-12-21T18:32:25Z", "lastAccess")
        try require(model.pathComponents == ["Users", "example", "Папка A"],
                    "components: \(model.pathComponents)")
        try require(model.currentPath == "/Users/example/Папка A", "currentPath")
    }

    /// A non-zero exit must surface as a typed failure carrying the CLI's own
    /// stderr, stripped of ANSI escapes.
    @MainActor
    private static func checkModelErrorANSI() async throws {
        let fixture = try Fixture(name: "error")
        defer { fixture.cleanup() }
        let script = try fixture.script(
            named: "mo-fail",
            body: """
                printf '\\033[31mfailed to scan directory: stat /nonexistent-xyz: \
                no such file or directory\\033[0m\\n' >&2
                exit 1
                """
        )
        let model = AnalyzeModel()
        model.load(path: "/nonexistent-xyz", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .failed ? true : nil
        }
        guard case .failed(let detail)? = model.failure else {
            throw CheckFailure(description: "Expected .failed, got \(String(describing: model.failure))")
        }
        try require(detail.contains("no such file or directory"), "detail: \(detail)")
        try require(!detail.contains("\u{1b}"), "the detail must be free of escapes: \(detail)")
        try require(model.directory == nil && model.scanningPath == nil,
                    "no directory or scanning path may remain after a failure")
    }

    /// Cancelling a running scan must kill the child and fall back to the idle
    /// pane when nothing was loaded yet.
    @MainActor
    private static func checkModelCancel() async throws {
        let fixture = try Fixture(name: "cancel")
        defer { fixture.cleanup() }
        let pidFile = fixture.directory.appendingPathComponent("child.pid").path
        let script = try fixture.script(
            named: "mo-slow",
            body: """
                printf '%s' "$$" > "\(pidFile)"
                exec /bin/sleep 30
                """
        )
        let model = AnalyzeModel()
        model.load(path: "/somewhere", executableOverride: script)
        let pid = try await wait(upTo: deadline(10)) { () -> Int32? in
            guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8) else { return nil }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try require(processAlive(pid), "the stub child must be running before cancel")

        model.cancel()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .idle ? true : nil
        }
        try require(model.scanningPath == nil && model.directory == nil,
                    "cancellation must clear the scanning state")
        _ = try await wait(upTo: deadline(5)) {
            processAlive(pid) ? nil : true
        }
    }

    /// A superseded scan must kill its child, and the newer result must win.
    @MainActor
    private static func checkModelSupersede() async throws {
        let fixture = try Fixture(name: "supersede")
        defer { fixture.cleanup() }
        let oldPIDFile = fixture.directory.appendingPathComponent("old.pid").path
        let slow = try fixture.script(
            named: "mo-old",
            body: """
                printf '%s' "$$" > "\(oldPIDFile)"
                exec /bin/sleep 30
                """
        )
        let fast = try fixture.script(
            named: "mo-new",
            body: Fixture.json(#"{"scan_status":"complete","path":"/fast-dir","overview":false,"entries":[],"total_size":0,"duration_ms":1}"#)
        )
        let model = AnalyzeModel()
        model.load(path: "/old-dir", executableOverride: slow)
        let oldPID = try await wait(upTo: deadline(10)) { () -> Int32? in
            guard let text = try? String(contentsOfFile: oldPIDFile, encoding: .utf8) else { return nil }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try require(processAlive(oldPID), "the first child must be running")

        model.load(path: "/fast-dir", executableOverride: fast)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/fast-dir" ? true : nil
        }
        _ = try await wait(upTo: deadline(5)) {
            processAlive(oldPID) ? nil : true
        }
        try require(model.directory?.path == "/fast-dir",
                    "the newer scan must win, got \(model.directory?.path ?? "nil")")
    }

    /// A result arriving for an older generation must be discarded; the current
    /// generation is adopted. Drives the model's internals directly so the
    /// guard is tested deterministically, not through a race.
    @MainActor
    private static func checkStaleResultGuards() async throws {
        let fixture = try Fixture(name: "stale")
        defer { fixture.cleanup() }
        let slow = try fixture.script(named: "mo-slow", body: "exec /bin/sleep 30")
        let model = AnalyzeModel()

        model.load(path: "/slow-dir", executableOverride: slow)
        try require(model.phase == .loading, "the model must be loading")

        // Generation 0 is stale now that a load bumped it to 1.
        model.adopt(generation: 0, result: directoryFixture(path: "/stale-dir"))
        model.finishCancelled(generation: 0)
        model.fail(generation: 0, failure: .generic)
        try require(model.phase == .loading && model.directory == nil && model.failure == nil,
                    "a stale generation must change nothing")

        // The current generation is adopted.
        model.adopt(generation: 1, result: directoryFixture(path: "/current-dir"))
        try require(model.phase == .loaded, "the current generation must load")
        try require(model.directory?.path == "/current-dir", "the adopted directory")
        try require(model.pathComponents == ["current-dir"], "components of the adopted path")

        // Cancelling a superseded scan falls back to the shown directory.
        model.load(path: "/child-dir", executableOverride: slow)
        try require(model.phase == .loading, "the second load must start")
        model.cancel()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded ? true : nil
        }
        try require(model.directory?.path == "/current-dir",
                    "cancellation must fall back to the last successful directory")
    }

    /// Drill-down through a directory entry and go-up / breadcrumb jumps must
    /// move the scanned path accordingly; a file entry never navigates.
    @MainActor
    private static func checkDrillDownAndUp() async throws {
        let fixture = try Fixture(name: "tree")
        defer { fixture.cleanup() }
        let root = Fixture.json(#"{"scan_status":"complete","path":"/root","overview":false,"entries":[{"scan_status":"complete","name":"child","path":"/root/child","size":100,"is_dir":true}],"total_size":100,"duration_ms":1}"#)
        let child = Fixture.json(#"{"scan_status":"complete","path":"/root/child","overview":false,"entries":[{"scan_status":"complete","name":"f.txt","path":"/root/child/f.txt","size":100,"is_dir":false}],"total_size":100,"duration_ms":1}"#)
        let slash = Fixture.json(#"{"scan_status":"complete","path":"/","overview":false,"entries":[],"total_size":0,"duration_ms":1}"#)
        let script = try fixture.script(
            named: "mo-tree",
            body: """
                case "$3" in
                  /root) \(root) ;;
                  /root/child) \(child) ;;
                  "") \(slash) ;;
                  *) exit 1 ;;
                esac
                """
        )
        let model = AnalyzeModel()

        model.load(path: "/root", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root" ? true : nil
        }
        try require(model.pathComponents == ["root"], "root components")

        guard let childEntry = model.directory?.entries.first(where: { $0.name == "child" }) else {
            throw CheckFailure(description: "The stub root must list the child directory")
        }
        model.open(childEntry)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root/child" ? true : nil
        }
        try require(model.pathComponents == ["root", "child"], "child components")
        try require(model.currentPath == "/root/child", "child currentPath")

        guard let fileEntry = model.directory?.entries.first(where: { $0.name == "f.txt" }) else {
            throw CheckFailure(description: "The stub child must list the file")
        }
        model.open(fileEntry)
        try require(model.phase == .loaded && model.directory?.path == "/root/child",
                    "opening a file entry must not navigate")

        model.goUp()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root" ? true : nil
        }
        try require(model.pathComponents == ["root"], "goUp must return to the root level")

        model.goTo(index: 0)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/" ? true : nil
        }
        try require(model.pathComponents.isEmpty && model.currentPath == "/",
                    "goTo(0) must reach the root breadcrumb")
    }

    /// B6: the breadcrumb root scans with the CLI's machine-wide overview —
    /// `mo analyze --json` with no path argument — instead of walking `/`
    /// entry by entry, which takes minutes on this machine.
    @MainActor
    private static func checkRootUsesOverview() async throws {
        let fixture = try Fixture(name: "overview")
        defer { fixture.cleanup() }
        let argvFile = fixture.directory.appendingPathComponent("argc").path
        let script = try fixture.script(named: "mo-overview", body: """
            printf '%s' "$#" > "\(argvFile)"
            printf '%s' '{"scan_status":"partial","path":"/","overview":true,"entries":[]}'
            """)
        let model = AnalyzeModel()
        model.load(path: "/", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.overview == true ? true : nil
        }
        try require(try String(contentsOfFile: argvFile, encoding: .utf8) == "2",
                    "the root child gets no path argument")
        try require(model.currentPath == "/", "the overview is the root level")
    }

    /// B4: a return to a visited level comes from the cache — no CLI call —
    /// while the explicit Rescan always runs the CLI again. The counter file
    /// of the stub counts the invocations, and the stub stamps each result
    /// with its call number so a cached level is recognisable.
    @MainActor
    private static func checkVisitedDirectoryCache() async throws {
        let fixture = try Fixture(name: "cache")
        defer { fixture.cleanup() }
        let counter = fixture.directory.appendingPathComponent("calls").path
        let script = try fixture.script(named: "mo-cache", body: """
            n=$(cat "\(counter)" 2>/dev/null || printf 0)
            n=$((n + 1))
            printf '%s' "$n" > "\(counter)"
            case "$3" in
              /root) printf '{"scan_status":"complete","path":"/root","overview":false,"duration_ms":%s,"total_size":100,"entries":[{"scan_status":"complete","name":"child","path":"/root/child","size":100,"is_dir":true}]}' "$n" ;;
              /root/child) printf '{"scan_status":"complete","path":"/root/child","overview":false,"duration_ms":%s,"total_size":100,"entries":[]}' "$n" ;;
              *) exit 1 ;;
            esac
            """)
        let model = AnalyzeModel()
        let calls = { () -> Int in
            Int((try? String(contentsOfFile: counter, encoding: .utf8)) ?? "") ?? 0
        }

        model.load(path: "/root", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root" ? true : nil
        }
        try require(model.directory?.durationMs == 1, "the first load scans")
        try require(calls() == 1, "one CLI call: \(calls())")

        let child = try require(model.directory?.entries.first(where: { $0.name == "child" }),
                                "the stub lists the child")
        model.open(child)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root/child" ? true : nil
        }
        try require(model.directory?.durationMs == 2, "the drill-down scans")
        try require(calls() == 2, "two CLI calls: \(calls())")

        model.goUp()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root" ? true : nil
        }
        try require(model.directory?.durationMs == 1,
                    "goUp shows the cached scan, not a new one: \(String(describing: model.directory?.durationMs))")
        try require(calls() == 2, "goUp runs no CLI call: \(calls())")

        model.open(try require(model.directory?.entries.first(where: { $0.name == "child" }),
                               "the cached level still lists the child"))
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root/child" ? true : nil
        }
        try require(model.directory?.durationMs == 2, "the repeated drill-down is cached")
        try require(calls() == 2, "the repeated drill-down runs no CLI call: \(calls())")

        model.goUp()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/root" ? true : nil
        }
        model.rescan()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.durationMs == 3 ? true : nil
        }
        try require(calls() == 3, "the explicit Rescan runs the CLI again: \(calls())")

        model.reset()
        model.load(path: "/root", executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.durationMs == 4 ? true : nil
        }
        try require(calls() == 4, "reset drops the cache: \(calls())")
    }

    /// Cancelling a scan that races a failing child must never surface as a
    /// failure: the phase falls back to idle and the child is reaped.
    @MainActor
    private static func checkCancelRaceWithFailure() async throws {
        let fixture = try Fixture(name: "race")
        defer { fixture.cleanup() }
        let pidFile = fixture.directory.appendingPathComponent("child.pid").path
        let signalFile = fixture.directory.appendingPathComponent("signal").path
        let script = try fixture.script(
            named: "mo-race",
            body: """
                printf '%s' "$$" > "\(pidFile)"
                # Exit with an error the moment the test signals, so the failure
                # and the cancellation land at the same time.
                i=0
                while [ ! -f "\(signalFile)" ] && [ $i -lt 200 ]; do
                    sleep 0.05
                    i=$((i + 1))
                done
                exit 3
                """
        )
        let model = AnalyzeModel()
        model.load(path: "/raced", executableOverride: script)
        let pid = try await wait(upTo: deadline(10)) { () -> Int32? in
            guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8) else { return nil }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try require(processAlive(pid), "the stub child must be running")

        // Signal and cancel in the same turn: whichever outcome wins the
        // race, the published state is the cancellation fallback.
        try "go".write(toFile: signalFile, atomically: true, encoding: .utf8)
        model.cancel()
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .idle ? true : nil
        }
        try require(model.failure == nil,
                    "cancellation must never surface as a failure, got \(String(describing: model.failure))")
        try require(model.scanningPath == nil, "the scanning path must clear")
        _ = try await wait(upTo: deadline(5)) {
            processAlive(pid) ? nil : true
        }
    }

    /// A zero-size directory has no treemap area but stays reachable: `open`
    /// loads it like any other folder.
    @MainActor
    private static func checkZeroSizeFolderOpens() async throws {
        let fixture = try Fixture(name: "zerosize")
        defer { fixture.cleanup() }
        let root = fixture.directory.path
        let child = root + "/zero"
        let parentJSON = Fixture.json("""
            {"scan_status":"complete","path":"\(root)","overview":false,"entries":[\
            {"scan_status":"complete","name":"zero","path":"\(child)","size":0,"is_dir":true}\
            ],"total_size":0,"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let childJSON = Fixture.json("""
            {"scan_status":"complete","path":"\(child)","overview":false,"entries":[],\
            "total_size":0,"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let script = try fixture.script(
            named: "mo-zero",
            body: """
                case "$3" in
                  "\(root)") \(parentJSON) ;;
                  "\(child)") \(childJSON) ;;
                  *) exit 1 ;;
                esac
                """
        )
        let model = AnalyzeModel()
        model.load(path: root, executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == root ? true : nil
        }
        guard let zero = model.directory?.entries.first(where: { $0.name == "zero" }) else {
            throw CheckFailure(description: "The stub must list the zero-size folder")
        }
        try require(zero.isDir && zero.size == 0, "the fixture entry is a zero-size folder")
        model.open(zero)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == child ? true : nil
        }
        try require(model.pathComponents == AnalyzeModel.components(of: child),
                    "the breadcrumb must follow the opened folder")
    }

    // MARK: Rust bridge fixtures

    /// The CLI fixtures parse through the real Rust bridge: a success record,
    /// an empty directory, a JSONL error object and broken JSON.
    private static func checkBridgeFixtures(resourcePath: String) async throws {
        let fixtures = fixturesDirectory(resourcePath: resourcePath)
        let fixture = try Fixture(name: "bridge")
        defer { fixture.cleanup() }

        let scanner = AnalyzeScanner()

        let success = try fixture.script(
            named: "mo-line1",
            body: "sed -n '1p' '\(fixtures)/analyze.jsonl'"
        )
        let directory = try await scanner.scan(executable: success,
                                               path: "/Users/example/Папка A",
                                               timeoutSecs: 0)
        try require(directory.path == "/Users/example/Папка A", "path")
        try require(directory.entries.count == 1, "entries")
        try require(directory.entries[0].name == "file.txt", "entry name")
        try require(directory.entries[0].lastAccess == "2026-12-21T18:32:25Z", "lastAccess")
        try require(directory.totalSize == 4096 && directory.durationMs == 101, "totals")

        let empty = try fixture.script(
            named: "mo-line2",
            body: "sed -n '2p' '\(fixtures)/analyze.jsonl'"
        )
        let emptyDirectory = try await scanner.scan(executable: empty,
                                                    path: "/Users/example/Empty",
                                                    timeoutSecs: 0)
        try require(emptyDirectory.entries.isEmpty && emptyDirectory.totalSize == 0,
                    "the empty fixture must parse as an empty directory")

        let missing = try fixture.script(
            named: "mo-missing",
            body: "sed -n '1p' '\(fixtures)/analyze-missing.jsonl'"
        )
        do {
            _ = try await scanner.scan(executable: missing,
                                       path: "/Users/example/Missing",
                                       timeoutSecs: 0)
            throw CheckFailure(description: "The error object must not parse as a directory")
        } catch MoleError.Failed(_, let detail) {
            try require(detail.contains("no such file or directory"), "detail: \(detail)")
        }

        let broken = try fixture.script(named: "mo-broken", body: "printf 'not json\\n'")
        do {
            _ = try await scanner.scan(executable: broken, path: "/x", timeoutSecs: 0)
            throw CheckFailure(description: "Broken JSON must not parse")
        } catch MoleError.Parse(let detail) {
            try require(!detail.isEmpty, "the parse error must explain itself")
        }

        // A relative scan path is rejected before anything launches.
        do {
            _ = try await scanner.scan(executable: success, path: "relative/path",
                                       timeoutSecs: 0)
            throw CheckFailure(description: "A relative scan path must be rejected")
        } catch MoleError.InvalidPath {
            // The interface maps this to a localized failure.
        }
    }

    /// The scan bound travels through the bridge: a child slower than the
    /// bound its caller passed is killed and reported as [`MoleError::TimedOut`]
    /// — the adaptive timeout the interface chooses per scan (a chosen path
    /// runs under the long bound, a standard location under the short one).
    private static func checkTimeoutBound() async throws {
        let fixture = try Fixture(name: "timeout-bound")
        defer { fixture.cleanup() }
        let slow = try fixture.script(named: "mo-slow", body: "exec /bin/sleep 5")
        do {
            _ = try await AnalyzeScanner().scan(executable: slow, path: "/somewhere",
                                                timeoutSecs: 1)
            throw CheckFailure(description: "a child past its bound must time out")
        } catch MoleError.TimedOut {
            // The interface maps this to a localized failure with its hint.
        }
    }

    // MARK: Localization

    private static func checkLocalizationTables(resourcePath: String) throws {
        let english = L10n.table(language: "en", resourcePath: resourcePath)
        let russian = L10n.table(language: "ru", resourcePath: resourcePath)
        try require(!english.isEmpty && !russian.isEmpty,
                    "Localization tables must not be empty")
        try require(Set(english.keys) == Set(russian.keys),
                    "EN and RU tables must share the same keys")

        let required = [
            "analyze.start", "analyze.root",
            "analyze.scanning", "analyze.rescan", "analyze.total",
            "analyze.overview", "analyze.partial", "analyze.partialHint",
            "analyze.empty", "analyze.largest", "analyze.treemapLabel",
            "analyze.pickHint", "analyze.open", "analyze.showInFinder",
            "analyze.quickLook", "analyze.moveToTrash", "analyze.trashConfirm",
            "analyze.anotherLocation", "analyze.error", "analyze.error.unavailable",
            "analyze.error.timedOut", "analyze.error.failed",
            "analyze.error.parse", "analyze.error.launch",
            "analyze.sizeUnknown", "analyze.noAccess", "analyze.unsizedFolders",
            "analyze.trash.stale", "analyze.trash.notChild", "analyze.trash.protected",
            "analyze.trash.symlink", "analyze.trash.changed", "analyze.trash.failed",
        ]
        for key in required {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        // Every key the views call with arguments must keep the specifier in
        // both languages.
        for key in ["analyze.scanning", "analyze.total", "analyze.trashConfirm",
                    "analyze.error.failed", "analyze.error.launch",
                    "analyze.trash.failed"] {
            try require((english[key] ?? "").contains("%@"),
                        "\(key) must take a string argument in EN")
            try require((russian[key] ?? "").contains("%@"),
                        "\(key) must take a string argument in RU")
        }
    }

    // MARK: Live CLI (opt-in)

    @MainActor
    private static func checkLiveScanDrillUp() async throws {
        guard let executable = MoleCLI.detectExecutable() else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let caches = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches")
        let model = AnalyzeModel()
        model.load(path: caches.path)
        _ = try await wait(upTo: deadline(60)) {
            model.phase == .loaded && model.directory?.path == caches.path ? true : nil
        }
        guard let directory = model.directory, !directory.entries.isEmpty else {
            throw CheckFailure(description: "The live scan of \(caches.path) produced no entries")
        }
        guard let target = directory.entries
            .filter({ $0.isDir })
            .max(by: { ($0.size ?? -1) < ($1.size ?? -1) }) else {
            throw CheckFailure(description: "The live cache must contain a directory")
        }
        print("live: \(directory.entries.count) entries, drilling into \(target.name)")

        model.open(target)
        _ = try await wait(upTo: deadline(90)) {
            model.phase == .loaded && model.directory?.path == target.path ? true : nil
        }
        try require(model.pathComponents.count ==
                    AnalyzeModel.components(of: caches.path).count + 1,
                    "the breadcrumb must grow by one component")

        model.goUp()
        _ = try await wait(upTo: deadline(60)) {
            model.phase == .loaded && model.directory?.path == caches.path ? true : nil
        }
        print("live: scanned \(caches.path) via \(executable), "
            + "drilled into \(target.name) and back")
    }

    /// Start a long scan of `~/Library`, let the child appear, cancel, and
    /// prove with pgrep that no `mo analyze` process survives. The scan itself
    /// is never awaited to completion.
    @MainActor
    private static func checkLiveCancel() async throws {
        guard MoleCLI.detectExecutable() != nil else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
        let model = AnalyzeModel()
        model.load(path: library.path)

        // Track this scan's child by its command line: a foreign `analyze-go`
        // process must not mask a missing kill.
        let childPID = try await wait(upTo: deadline(15)) { () -> Int32? in
            pgrepAnalyze().first { $0.command.contains(library.path) }?.pid
        }
        model.cancel()
        _ = try await wait(upTo: deadline(15)) {
            processAlive(childPID) ? nil : true
        }
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .idle ? true : nil
        }
        try require(model.scanningPath == nil, "cancellation must clear the scanning path")
        try require(!pgrepAnalyze().contains { $0.pid == childPID },
                    "the cancelled child must disappear from pgrep")
        print("live: cancelled a ~/Library scan; child \(childPID) reaped")
    }

    @MainActor
    private static func checkLiveMissingPath() async throws {
        guard MoleCLI.detectExecutable() != nil else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let model = AnalyzeModel()
        model.load(path: "/nonexistent-xyz")
        _ = try await wait(upTo: deadline(20)) {
            model.phase == .failed ? true : nil
        }
        guard case .failed(let detail)? = model.failure else {
            throw CheckFailure(description: "Expected a localized failure, got "
                + "\(String(describing: model.failure))")
        }
        try require(detail.contains("no such file or directory"),
                    "the CLI detail must survive the bridge: \(detail)")
        print("live: missing path reports \(detail)")
    }

    /// Trash safety: a self-created file inside the loaded folder is moved and
    /// the folder is rescanned (never `/`); foreign, protected, symlinked and
    /// changed objects are rejected without being touched.
    @MainActor
    private static func checkTrashSafety() async throws {
        let fixture = try Fixture(name: "trash")
        defer { fixture.cleanup() }

        // A real file with a real size inside the scanned folder.
        let file = fixture.directory.appendingPathComponent("mole-trash-\(UUID()).txt")
        try "temporary content".write(to: file, atomically: true, encoding: .utf8)
        let realSize = try require(
            FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64,
            "the test file must report a size")

        let rootJSON = Fixture.json("""
            {"scan_status":"complete","path":"\(fixture.directory.path)","overview":false,\
            "entries":[{"scan_status":"complete","name":"\(file.lastPathComponent)",\
            "path":"\(file.path)","size":\(realSize),"is_dir":false},\
            {"scan_status":"complete","name":"nested.txt","path":"\(fixture.directory.path)/sub/nested.txt",\
            "size":5,"is_dir":false}],\
            "total_size":\(realSize + 5),"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let stub = try fixture.script(
            named: "mo-trash",
            body: """
                case "$3" in
                  "\(fixture.directory.path)") \(rootJSON) ;;
                  /Library) \(Fixture.json(#"{"scan_status":"complete","path":"/Library","overview":false,"entries":[{"scan_status":"complete","name":"Caches","path":"/Library/Caches","size":10,"is_dir":true}],"total_size":10,"duration_ms":1}"#)) ;;
                  *) exit 1 ;;
                esac
                """
        )
        let trashedURL = { (name: String) in
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".Trash")
                .appendingPathComponent(name)
        }

        // 1a. A truly foreign file (in a separate directory, not nested in
        // the loaded one) is rejected at request time: it is not part of the
        // shown directory.
        let outside = try Fixture(name: "foreign")
        defer { outside.cleanup() }
        let outsideFile = outside.directory.appendingPathComponent("other.txt")
        try "elsewhere".write(to: outsideFile, atomically: true, encoding: .utf8)
        let foreign = try await loadedModel(fixture: fixture, script: stub,
                                            path: fixture.directory.path)
        let foreignEntry = AnalyzeEntry(name: "other", path: outsideFile.path,
                                        size: 9, isDir: false, scanStatus: .complete,
                                        lastAccess: nil, insight: false)
        foreign.requestTrash(foreignEntry)
        try require(foreign.pendingTrash == nil,
                    "a file outside the loaded directory must not stick, got \(String(describing: foreign.pendingTrash))")
        try require(foreign.trashError == nil, "a rejected request reports no error")

        // 1b. An entry the scan lists but that is not a direct child of the
        // shown directory (nested deeper) is rejected at confirmation.
        let nested = AnalyzeEntry(name: "nested.txt",
                                  path: fixture.directory.path + "/sub/nested.txt",
                                  size: 5, isDir: false, scanStatus: .complete,
                                  lastAccess: nil, insight: false)
        foreign.requestTrash(nested)
        foreign.confirmTrash(token: try require(foreign.pendingTrash, "the request must stick"))
        try require(foreign.trashError == .notChild,
                    "a nested path must be rejected, got \(String(describing: foreign.trashError))")

        // 2. A protected root descendant is rejected.
        let library = try await loadedModel(fixture: fixture, script: stub, path: "/Library")
        guard let caches = library.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list /Library/Caches")
        }
        library.requestTrash(caches)
        library.confirmTrash(token: try require(library.pendingTrash, "the request must stick"))
        try require(library.trashError == .protectedRoot,
                    "a protected path must be rejected, got \(String(describing: library.trashError))")

        // 3. A symbolic link is rejected and its target stays.
        let target = fixture.directory.appendingPathComponent("target-dir")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let link = fixture.directory.appendingPathComponent("link-dir")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let linkStub = try fixture.script(
            named: "mo-link",
            body: Fixture.json("""
                {"scan_status":"complete","path":"\(fixture.directory.path)","overview":false,\
                "entries":[{"scan_status":"complete","name":"link-dir","path":"\(link.path)",\
                "size":0,"is_dir":true}],"total_size":0,"duration_ms":1}
                """.trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let linked = try await loadedModel(fixture: fixture, script: linkStub,
                                           path: fixture.directory.path)
        guard let linkEntry = linked.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list the symlink")
        }
        linked.requestTrash(linkEntry)
        linked.confirmTrash(token: try require(linked.pendingTrash, "the request must stick"))
        try require(linked.trashError == .symlink,
                    "a symlink must be rejected, got \(String(describing: linked.trashError))")
        try require(FileManager.default.fileExists(atPath: target.path),
                    "the symlink target must stay untouched")

        // 4. A changed size is rejected, the object stays, and the folder is
        // rescanned for a fresh preview.
        let wrongSizeJSON = Fixture.json("""
            {"scan_status":"complete","path":"\(fixture.directory.path)","overview":false,\
            "entries":[{"scan_status":"complete","name":"\(file.lastPathComponent)",\
            "path":"\(file.path)","size":999,"is_dir":false}],\
            "total_size":999,"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let wrongStub = try fixture.script(
            named: "mo-changed",
            body: wrongSizeJSON
        )
        let changed = try await loadedModel(fixture: fixture, script: wrongStub,
                                            path: fixture.directory.path)
        guard let changedEntry = changed.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list the test file")
        }
        changed.requestTrash(changedEntry)
        changed.confirmTrash(token: try require(changed.pendingTrash, "the request must stick"))
        try require(changed.trashError == .changed,
                    "a changed size must be rejected, got \(String(describing: changed.trashError))")
        try require(FileManager.default.fileExists(atPath: file.path),
                    "the changed object must stay untouched")
        _ = try await wait(upTo: deadline(10)) {
            changed.phase == .loaded && changed.directory?.path == fixture.directory.path
                ? true : nil
        }

        // 5. The real move: the file lands in the Trash and the rescan goes to
        // the loaded directory, never to `/`.
        let moved = try await loadedModel(fixture: fixture, script: stub,
                                          path: fixture.directory.path)
        guard let movedEntry = moved.directory?.entries
            .first(where: { $0.name == file.lastPathComponent }) else {
            throw CheckFailure(description: "The stub must list the test file")
        }
        moved.requestTrash(movedEntry)
        moved.confirmTrash(token: try require(moved.pendingTrash, "the request must stick"))
        try require(moved.trashError == nil,
                    "the move must succeed, got \(String(describing: moved.trashError))")
        try require(!FileManager.default.fileExists(atPath: file.path),
                    "the file must leave its original location")
        try require(FileManager.default.fileExists(atPath: trashedURL(file.lastPathComponent).path),
                    "the file must appear in the Trash")
        _ = try await wait(upTo: deadline(10)) {
            moved.phase == .loaded && moved.directory?.path == fixture.directory.path
                ? true : nil
        }
        try require(moved.directory?.path != "/",
                    "the rescan must target the loaded directory, not the root")
        try? FileManager.default.removeItem(at: trashedURL(file.lastPathComponent))
        try? FileManager.default.removeItem(at: target)
    }

    /// A pending trash request describes the old directory and must not
    /// survive a load or a reset.
    @MainActor
    private static func checkStaleTrashRequest() async throws {
        let fixture = try Fixture(name: "stale-trash")
        defer { fixture.cleanup() }
        let first = try fixture.script(
            named: "mo-first",
            body: Fixture.json(#"{"scan_status":"complete","path":"/first","overview":false,"entries":[{"scan_status":"complete","name":"a","path":"/first/a","size":1,"is_dir":false}],"total_size":1,"duration_ms":1}"#)
        )
        let second = try fixture.script(
            named: "mo-second",
            body: Fixture.json(#"{"scan_status":"complete","path":"/second","overview":false,"entries":[{"scan_status":"complete","name":"a","path":"/second/a","size":1,"is_dir":false}],"total_size":1,"duration_ms":1}"#)
        )
        let model = AnalyzeModel()
        model.load(path: "/first", executableOverride: first)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/first" ? true : nil
        }
        guard let entry = model.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list an entry")
        }
        model.requestTrash(entry)
        try require(model.pendingTrash != nil, "the request must stick")

        model.load(path: "/second", executableOverride: second)
        try require(model.pendingTrash == nil,
                    "a load must clear the pending trash request")

        // The second directory must be fully shown before it offers the Trash.
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == "/second" ? true : nil
        }
        model.requestTrash(AnalyzeEntry(name: "a", path: "/second/a", size: 1,
                                        isDir: false, scanStatus: .complete,
                                        lastAccess: nil, insight: false))
        try require(model.pendingTrash != nil, "the request must stick")
        model.reset()
        try require(model.pendingTrash == nil,
                    "a reset must clear the pending trash request")
    }

    /// The trash gates: a request only sticks for a fully loaded directory
    /// whose listing contains the entry, an unavailable entry is never trash
    /// material, a replaced object (same path and size, different identity)
    /// is rejected with a rescan, and the protected roots cover the new
    /// system paths while the home directory and the user temp stay open.
    @MainActor
    private static func checkTrashGates() async throws {
        let fixture = try Fixture(name: "gates")
        defer { fixture.cleanup() }

        // G1: A request during loading is rejected; a forged confirm is inert.
        let slow = try fixture.script(named: "mo-slow", body: "exec /bin/sleep 30")
        let loading = AnalyzeModel()
        loading.load(path: "/gated", executableOverride: slow)
        try require(loading.phase == .loading, "the model must be loading")
        let gated = AnalyzeEntry(name: "a", path: "/gated/a", size: 1, isDir: false,
                                 scanStatus: .complete, lastAccess: nil, insight: false)
        loading.requestTrash(gated)
        try require(loading.pendingTrash == nil,
                    "a request during loading must be rejected, got \(String(describing: loading.pendingTrash))")
        let forged = AnalyzeTrashRequest(entry: gated, directoryPath: "/gated",
                                         generation: 0, fileIdentity: nil)
        loading.confirmTrash(token: forged)
        try require(loading.pendingTrash == nil && loading.trashError == nil,
                    "a forged confirm against a loading model must be inert")
        loading.cancel()

        // G2: An unavailable entry is not trash material.
        let lockedJSON = Fixture.json("""
            {"scan_status":"partial","path":"\(fixture.directory.path)","overview":false,\
            "entries":[{"scan_status":"unavailable","name":"locked",\
            "path":"\(fixture.directory.path)/locked","size":0,"is_dir":true}],\
            "total_size":0,"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let lockedStub = try fixture.script(named: "mo-locked", body: lockedJSON)
        let lockedModel = try await loadedModel(fixture: fixture, script: lockedStub,
                                                path: fixture.directory.path)
        guard let lockedEntry = lockedModel.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list the locked folder")
        }
        lockedModel.requestTrash(lockedEntry)
        try require(lockedModel.pendingTrash == nil,
                    "an unavailable entry must not be offered for the Trash")

        // G3: A replaced object at the same path and size has a different
        // identity and is rejected; the folder is rescanned for a fresh
        // preview and the replacement stays.
        let file = fixture.directory.appendingPathComponent("mole-gates-\(UUID()).txt")
        try "gate content!!".write(to: file, atomically: true, encoding: .utf8)
        let realSize = try require(
            FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64,
            "the gate file must report a size")
        let identityStub = Fixture.json("""
            {"scan_status":"complete","path":"\(fixture.directory.path)","overview":false,\
            "entries":[{"scan_status":"complete","name":"\(file.lastPathComponent)",\
            "path":"\(file.path)","size":\(realSize),"is_dir":false}],\
            "total_size":\(realSize),"duration_ms":1}
            """.trimmingCharacters(in: .whitespacesAndNewlines))
        let idModel = try await loadedModel(
            fixture: fixture,
            script: try fixture.script(named: "mo-identity", body: identityStub),
            path: fixture.directory.path)
        guard let gateEntry = idModel.directory?.entries.first else {
            throw CheckFailure(description: "The stub must list the gate file")
        }
        idModel.requestTrash(gateEntry)
        let token = try require(idModel.pendingTrash, "the request must stick")
        // Replace the object: same path, same byte count, different inode.
        try FileManager.default.removeItem(at: file)
        try String(repeating: "X", count: Int(realSize))
            .write(to: file, atomically: true, encoding: .utf8)
        idModel.confirmTrash(token: token)
        try require(idModel.trashError == .changed,
                    "a replaced object must be rejected, got \(String(describing: idModel.trashError))")
        try require(FileManager.default.fileExists(atPath: file.path),
                    "the replacement must stay untouched")
        _ = try await wait(upTo: deadline(10)) {
            idModel.phase == .loaded && idModel.directory?.path == fixture.directory.path
                ? true : nil
        }

        // G4: The protected roots (canonically) and the two open areas.
        try require(AnalyzeModel.isProtected("/Applications/Mole GUI.app"),
                    "/Applications must be protected")
        try require(AnalyzeModel.isProtected("/etc/hosts"), "/etc must be protected")
        try require(AnalyzeModel.isProtected("/var/log/system.log"), "/var must be protected")
        try require(AnalyzeModel.isProtected("/tmp/scratch"), "/tmp must be protected")
        try require(AnalyzeModel.isProtected("/private/tmp/scratch"),
                    "the real spelling of /tmp must be protected too")
        try require(AnalyzeModel.isProtected("/System/Library/LaunchDaemons"),
                    "/System must be protected")
        try require(AnalyzeModel.isProtected("/Library/Caches"), "/Library must be protected")
        let home = FileManager.default.homeDirectoryForCurrentUser
        try require(!AnalyzeModel.isProtected(home.appendingPathComponent("Desktop/x").path),
                    "the home directory must stay trashable")
        try require(!AnalyzeModel.isProtected(home.appendingPathComponent("Library/Caches/x").path),
                    "the user library must stay trashable")
        try require(AnalyzeModel.isProtected(home.appendingPathComponent(".Trash/x").path),
                    "the Trash itself must stay protected")
        try require(!AnalyzeModel.isProtected(NSTemporaryDirectory() + "mole-gates-x"),
                    "the per-user temp directory stays trashable")
    }

    /// The size rules the views render: unknown versus measured, the
    /// unmeasured folder section, the percentage denominator cap and the
    /// `+` marker on partial entries.
    @MainActor
    private static func checkSizeHelpers() throws {
        func entry(_ name: String, size: Int64?, isDir: Bool, _ status: ScanStatus) -> AnalyzeEntry {
            AnalyzeEntry(name: name, path: "/d/" + name, size: size, isDir: isDir,
                         scanStatus: status, lastAccess: nil, insight: false)
        }

        // Unknown sizes carry no measurement; a measured zero does.
        try require(AnalyzeModel.measurableSize(of: entry("u", size: 0, isDir: true, .unavailable)) == nil,
                    "an unavailable entry has no measurable size")
        try require(AnalyzeModel.measurableSize(of: entry("n", size: nil, isDir: false, .complete)) == nil,
                    "a missing size stays unknown")
        try require(AnalyzeModel.measurableSize(of: entry("z", size: 0, isDir: false, .complete)) == 0,
                    "a measured zero is a measurement")

        // Zero-size and unknown directories belong to the openable section.
        try require(AnalyzeModel.isInUnmeasuredFolderSection(entry("zd", size: 0, isDir: true, .complete)),
                    "a zero-size directory must be openable from the list")
        try require(AnalyzeModel.isInUnmeasuredFolderSection(entry("nd", size: nil, isDir: true, .complete)),
                    "an unmeasured directory must be openable from the list")
        try require(AnalyzeModel.isInUnmeasuredFolderSection(entry("ud", size: 0, isDir: true, .unavailable)),
                    "an unavailable directory must be openable from the list")
        try require(!AnalyzeModel.isInUnmeasuredFolderSection(entry("sd", size: 100, isDir: true, .complete)),
                    "a measured directory gets a tile instead")
        try require(!AnalyzeModel.isInUnmeasuredFolderSection(entry("f0", size: 0, isDir: false, .complete)),
                    "a zero-size file is not a folder-section entry")

        // The denominator is the largest of the known total, the measured
        // sum and 1, so a share never exceeds 100%.
        let measured = [entry("a", size: 50, isDir: false, .complete),
                        entry("b", size: 10, isDir: false, .complete)]
        try require(AnalyzeModel.percentageDenominator(totalSize: 100, entries: measured) == 100,
                    "a known total wins")
        try require(AnalyzeModel.percentageDenominator(totalSize: nil, entries: measured) == 60,
                    "without a total the measured sum is the denominator")
        try require(AnalyzeModel.percentageDenominator(totalSize: 0, entries: []) == 1,
                    "a known zero total still divides by 1, not 0")
        try require(AnalyzeModel.percentageDenominator(totalSize: 10, entries: measured) == 60,
                    "a too-small total falls back to the measured sum")
        try require(AnalyzeModel.percentageDenominator(
            totalSize: nil,
            entries: [entry("u", size: 0, isDir: false, .unavailable)]) == 1,
            "unmeasured entries never enter the denominator")

        // Shares: a real percentage, capped, and unknown stays nil.
        try require(AnalyzeModel.percent(of: measured[0], denominator: 100) == 50.0,
                    "a share of the known total")
        try require((AnalyzeModel.percent(of: measured[0], denominator: 60) ?? 0) <= 100,
                    "a share never exceeds 100%")
        try require(AnalyzeModel.percent(of: entry("u", size: 0, isDir: false, .unavailable),
                                         denominator: 60) == nil,
                    "an unmeasured entry has no share")

        // The `+` marker follows the entry's own partial status.
        try require(AnalyzeModel.isUnderestimate(entry("p", size: 5, isDir: false, .partial)),
                    "a partial entry underestimates")
        try require(!AnalyzeModel.isUnderestimate(entry("c", size: 5, isDir: false, .complete)),
                    "a complete entry does not")
        try require(!AnalyzeModel.isUnderestimate(entry("u", size: 5, isDir: false, .unavailable)),
                    "an unavailable entry carries no size to mark")
    }

    /// Loads a directory through the stub and waits until it is shown.
    @MainActor
    private static func loadedModel(fixture: Fixture, script: String, path: String)
        async throws -> AnalyzeModel {
        let model = AnalyzeModel()
        model.load(path: path, executableOverride: script)
        _ = try await wait(upTo: deadline(10)) {
            model.phase == .loaded && model.directory?.path == path ? true : nil
        }
        return model
    }

    /// A directory with a self-referencing symlink and an unreadable subfolder
    /// must scan without hanging: Mole reports what it could read and marks the
    /// result partial. The GUI never recurses, so cycles cannot trap it.
    @MainActor
    private static func checkLiveCyclesAndLocked() async throws {
        guard MoleCLI.detectExecutable() != nil else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let fixture = try Fixture(name: "live-cycles")
        defer {
            // Restore permissions so the cleanup can remove the folder.
            let locked = fixture.directory.appendingPathComponent("locked")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: locked.path)
            fixture.cleanup()
        }
        let locked = fixture.directory.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                              ofItemAtPath: locked.path)
        let loop = fixture.directory.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: loop,
                                                   withDestinationURL: fixture.directory)

        let model = AnalyzeModel()
        model.load(path: fixture.directory.path)
        _ = try await wait(upTo: deadline(30)) {
            model.phase == .loaded && model.directory?.path == fixture.directory.path
                ? true : nil
        }
        guard let directory = model.directory else {
            throw CheckFailure(description: "The cyclic scan produced no directory")
        }
        try require(directory.scanStatus == .partial,
                    "the unreadable folder must mark the scan partial, got \(directory.scanStatus)")
        guard let lockedEntry = directory.entries.first(where: { $0.name == "locked" }) else {
            throw CheckFailure(description: "The locked folder must still be listed")
        }
        try require(lockedEntry.scanStatus == .unavailable,
                    "the unreadable folder must be reported unavailable, got \(lockedEntry.scanStatus)")
        print("live: cyclic symlink and locked folder scanned as partial "
            + "(\(directory.entries.count) entries)")
    }

    /// The live trash check uses a self-created file inside a fresh temporary
    /// directory, so the post-move rescan stays small.
    @MainActor
    private static func checkLiveTrash() async throws {
        guard MoleCLI.detectExecutable() != nil else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let fixture = try Fixture(name: "live-trash")
        defer { fixture.cleanup() }
        let file = fixture.directory.appendingPathComponent("mole-live-trash-\(UUID()).txt")
        try "live trash content".write(to: file, atomically: true, encoding: .utf8)

        let model = AnalyzeModel()
        model.load(path: fixture.directory.path)
        _ = try await wait(upTo: deadline(30)) {
            model.phase == .loaded && model.directory?.path == fixture.directory.path ? true : nil
        }
        guard let entry = model.directory?.entries.first(where: { $0.path == file.path }) else {
            throw CheckFailure(description: "The live scan must list the test file")
        }
        model.requestTrash(entry)
        let token = try require(model.pendingTrash, "the request must stick")
        model.confirmTrash(token: token)
        try require(model.trashError == nil,
                    "the move must succeed, got \(String(describing: model.trashError))")
        try require(!FileManager.default.fileExists(atPath: file.path),
                    "the file must leave its original location")
        let trashed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash")
            .appendingPathComponent(file.lastPathComponent)
        try require(FileManager.default.fileExists(atPath: trashed.path),
                    "the file must appear in the Trash")
        // The post-move rescan targets the loaded directory, never the root.
        _ = try await wait(upTo: deadline(30)) {
            model.phase == .loaded && model.directory?.path == fixture.directory.path
                ? true : nil
        }
        try require(model.directory?.path != "/", "the rescan must not fall back to /")
        try? FileManager.default.removeItem(at: trashed)
        print("live: trashed \(file.lastPathComponent) and confirmed it in the Trash")
    }

    // MARK: Helpers

    /// The running `analyze` processes as (pid, command) pairs. The Homebrew
    /// `mo` wrapper execs the real binary, so an `mo analyze --json PATH`
    /// child shows up as `.../mole/<version>/libexec/bin/analyze-go --json
    /// PATH`; the pattern covers both shapes.
    private static func pgrepAnalyze() -> [(pid: Int32, command: String)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-fl", "mo analyze|analyze-go"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return []
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let pid = Int32(parts[0]) else { return nil }
            return (pid: pid, command: String(parts[1]))
        }
    }

    private static func deadline(_ seconds: UInt64) -> ContinuousClock.Instant {
        ContinuousClock().now + .seconds(Int(seconds))
    }

    private static func processAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    /// The `docs/cli-fixtures/1.77.0` directory, derived from the resources
    /// argument (`<repo>/MoleGUI/Resources`). `scripts/build.sh` runs the
    /// check from the repository root, so fixtures are found next to the
    /// sources; they are not packaged into the app bundle.
    private static func fixturesDirectory(resourcePath: String) -> String {
        let moleGUI = (resourcePath as NSString).deletingLastPathComponent
        let repositoryRoot = (moleGUI as NSString).deletingLastPathComponent
        return (repositoryRoot as NSString).appendingPathComponent("docs/cli-fixtures/1.77.0")
    }

    private static func directoryFixture(path: String) -> AnalyzeDirectory {
        AnalyzeDirectory(path: path, scanStatus: .complete, overview: false,
                         totalSize: 0, durationMs: 1, entries: [])
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw CheckFailure(description: message) }
        return value
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CheckFailure(description: message) }
    }

    @MainActor
    private static func wait<T>(upTo deadline: ContinuousClock.Instant,
                                for condition: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        while clock.now < deadline {
            if let result = condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CheckFailure(description: "Timed out waiting for the analyze check")
    }
}

/// A scratch directory with `mo` stand-in scripts, following the StatusCheck
/// fixture pattern: each script replays or fabricates `mo analyze --json`
/// output so the checks never depend on the real CLI.
private struct Fixture {
    let directory: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-analyze-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: false)
    }

    func script(named name: String, body: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true,
                                                 encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: url.path)
        return url.path
    }

    /// A script printing one line of a CLI fixture verbatim.
    static func analyzeLine(_ line: Int, of fixture: String, fixtures: String) -> String {
        "sed -n '\(line)p' '\(fixtures)/\(fixture)'"
    }

    /// A script printing one JSON object verbatim.
    static func json(_ object: String) -> String {
        "printf '%s\\n' '\(object)'"
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}