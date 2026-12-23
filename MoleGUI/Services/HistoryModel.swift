import Foundation

/// Why a history source could not be read or written. The interface
/// localizes these; `detail` carries the storage's own text.
enum HistoryFailure: Equatable {
    /// The CLI behind the source was not found.
    case unavailable
    /// The local store or the export failed; the detail explains.
    case storage(detail: String)
}

/// One parsed record of Mole's own history export.
struct MoleHistoryEntry: Identifiable {
    let id: Int
    /// A known-field line when the structure is recognized, otherwise the
    /// record's compact JSON — an unknown shape never crashes the pane.
    let text: String
}

/// A parsed `mo history --json` export: counters, record lines and the log
/// paths Mole reports. Every part degrades gracefully on an unknown shape.
struct MoleHistoryReport {
    /// Stream name (`operations`, `deletions`, …) to log file path.
    let logPaths: [String: String]
    let limit: Int?
    let sessionCount: Int
    let deletionCount: Int
    let sessionEntries: [MoleHistoryEntry]
    let deletionEntries: [MoleHistoryEntry]
    let rawText: String
}

/// The local report history (SQLite through the Rust `HistoryStore`) plus a
/// defensive parse of Mole's own `mo history --json` export.
///
/// The database lives at `~/Library/Application Support/Mole GUI/history.sqlite3`;
/// the path is injectable so the checks run on isolated data. A failing write
/// never breaks the interface: it surfaces through `storeFailure` and the
/// views show it softly.
@MainActor
final class HistoryModel: ObservableObject {
    /// The most recent local reports the History pane loads.
    static let recentLimit: Int64 = 100

    @Published private(set) var records: [HistoryRecord] = []
    @Published private(set) var moleReport: MoleHistoryReport?
    @Published private(set) var storeFailure: HistoryFailure?
    @Published private(set) var moleFailure: HistoryFailure?
    @Published private(set) var isLoadingMoleHistory = false

    /// The database path in use (injectable for tests).
    let storePath: String

    private let store: HistoryStore?

    init(path: String? = nil) {
        if let path {
            storePath = path
        } else {
            let support = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Mole GUI", isDirectory: true)
            storePath = support.appendingPathComponent("history.sqlite3").path
        }
        do {
            // The Rust side creates the parent directory itself.
            store = try HistoryStore(path: storePath)
        } catch {
            store = nil
            storeFailure = Self.failure(for: error)
        }
    }

    // MARK: Local reports

    /// Load the most recent local reports (at most `recentLimit`).
    func refresh() {
        guard let store else { return }
        do {
            records = try store.recent(limit: Self.recentLimit)
            storeFailure = nil
        } catch {
            storeFailure = Self.failure(for: error)
        }
    }

    /// Record one report. A failing write is soft: it surfaces through
    /// `storeFailure` and never propagates into the interface.
    func record(section: String,
                status: String,
                startedAt: String,
                finishedAt: String?,
                itemCount: UInt32,
                totalBytes: Int64,
                appliedCount: UInt32,
                skippedCount: UInt32,
                failedCount: UInt32,
                message: String?,
                details: [String]) {
        guard let store else { return }
        let record = NewHistoryRecord(section: section,
                                      status: status,
                                      startedAt: startedAt,
                                      finishedAt: finishedAt,
                                      itemCount: itemCount,
                                      totalBytes: totalBytes,
                                      appliedCount: appliedCount,
                                      skippedCount: skippedCount,
                                      failedCount: failedCount,
                                      message: message,
                                      details: details)
        do {
            _ = try store.record(record: record)
            storeFailure = nil
        } catch {
            storeFailure = Self.failure(for: error)
        }
    }

    /// Delete every locally stored report. Mole's own history is untouched.
    /// The interface confirms before calling this.
    func clear() {
        guard let store else { return }
        do {
            try store.clear()
            records = []
            storeFailure = nil
        } catch {
            storeFailure = Self.failure(for: error)
        }
    }

    // MARK: Mole's own history

    /// Run `mo history --json --limit 20` and parse the export defensively.
    /// A missing CLI marks the block unavailable; a read failure clears the
    /// parsed report and surfaces the typed failure.
    func refreshMoleHistory() async {
        guard let executable = MoleCLI.detectExecutable() else {
            moleReport = nil
            moleFailure = .unavailable
            return
        }
        await refreshMoleHistory(executable: executable)
    }

    /// Run the export through the given executable (a test seam may pass a
    /// stand-in script).
    func refreshMoleHistory(executable: String) async {
        isLoadingMoleHistory = true
        defer { isLoadingMoleHistory = false }
        do {
            let text = try await readMoleHistory(executable: executable)
            moleReport = Self.parseMoleHistory(text)
            moleFailure = nil
        } catch {
            moleReport = nil
            moleFailure = Self.failure(for: error)
        }
    }

    // MARK: Parsing

    /// Parse the `mo history --json` export. The top level must be an object;
    /// `logs` maps stream names to paths, `sessions` and `deletions` are
    /// arrays whose lengths are the counters. Each record line prefers known
    /// fields (time, action, target) and falls back to the record's compact
    /// JSON, so a future Mole format degrades instead of crashing.
    static func parseMoleHistory(_ text: String) -> MoleHistoryReport {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return MoleHistoryReport(logPaths: [:], limit: nil,
                                     sessionCount: 0, deletionCount: 0,
                                     sessionEntries: [], deletionEntries: [],
                                     rawText: text)
        }
        var logPaths: [String: String] = [:]
        if let logs = object["logs"] as? [String: Any] {
            for (key, value) in logs {
                if let path = value as? String {
                    logPaths[key] = path
                }
            }
        }
        let limit = (object["limit"] as? NSNumber)?.intValue
        let sessions = (object["sessions"] as? [Any]) ?? []
        let deletions = (object["deletions"] as? [Any]) ?? []
        return MoleHistoryReport(
            logPaths: logPaths,
            limit: limit,
            sessionCount: sessions.count,
            deletionCount: deletions.count,
            sessionEntries: sessions.enumerated().map {
                MoleHistoryEntry(id: $0.offset, text: entryLine($0.element))
            },
            deletionEntries: deletions.enumerated().map {
                MoleHistoryEntry(id: $0.offset, text: entryLine($0.element))
            },
            rawText: text)
    }

    /// One record line: the known fields when the shape is recognized, the
    /// compact JSON otherwise.
    private static func entryLine(_ element: Any) -> String {
        guard let object = element as? [String: Any] else {
            return compactJSON(of: element) ?? String(describing: element)
        }
        var parts: [String] = []
        for key in ["timestamp", "time", "date", "created_at", "started_at", "finished_at", "at"] {
            if let value = object[key] as? String, !value.isEmpty {
                parts.append(value)
                break
            }
        }
        for key in ["action", "operation", "type", "event", "kind"] {
            if let value = object[key] as? String, !value.isEmpty {
                parts.append(value)
                break
            }
        }
        for key in ["path", "target", "file", "app", "name", "item"] {
            if let value = object[key] as? String, !value.isEmpty {
                parts.append(value)
                break
            }
        }
        if parts.isEmpty {
            return compactJSON(of: object) ?? String(describing: object)
        }
        return parts.joined(separator: " · ")
    }

    private static func compactJSON(of value: Any) -> String? {
        // `data(withJSONObject:)` raises (not throws) when the top level is a
        // bare scalar, so wrap those: the record's own text still shows.
        let serializable: Any
        if value is [String: Any] || value is [Any] {
            serializable = value
        } else {
            serializable = ["value": value]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: serializable,
                                                     options: [.sortedKeys])
        else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func failure(for error: Error) -> HistoryFailure {
        if let error = error as? MoleError {
            switch error {
            case .NotFound:
                return .unavailable
            case .Storage(let detail), .InvalidPath(let detail):
                return .storage(detail: detail)
            case .RelativePath, .Launch, .Cancelled, .TimedOut,
                 .Failed, .MissingVersion, .Parse,
                 .ApplyDisabled, .StalePreview, .ExclusionNotInPreview:
                return .storage(detail: String(describing: error))
            }
        }
        return .storage(detail: error.localizedDescription)
    }
}