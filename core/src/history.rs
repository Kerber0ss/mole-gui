//! Local operation history (SQLite via `rusqlite`) and Mole's own history
//! export.
//!
//! The GUI records every preview, apply, cancellation and failure in a local
//! `reports` table so history survives relaunches. Mole keeps its own log of
//! operations and deletions; `read_mole_history` runs `mo history --json
//! --limit 20` and hands the raw (ANSI-free) JSON to the interface, which
//! parses it defensively.

use std::{fs, path::Path, process::Stdio, sync::{Arc, Mutex}, time::Duration};

use rusqlite::Connection;
use tokio::{process::Command, time::timeout};

use crate::{launch_error, strip_ansi, MoleError, CHILD_PATH};

/// Mole's history export is a small local read; bound it tightly.
const HISTORY_TIMEOUT_SECS: u64 = 30;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS reports (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    section TEXT NOT NULL,
    status TEXT NOT NULL,
    started_at TEXT NOT NULL,
    finished_at TEXT,
    item_count INTEGER NOT NULL DEFAULT 0,
    total_bytes INTEGER NOT NULL DEFAULT 0,
    applied_count INTEGER NOT NULL DEFAULT 0,
    skipped_count INTEGER NOT NULL DEFAULT 0,
    failed_count INTEGER NOT NULL DEFAULT 0,
    message TEXT,
    details_json TEXT
);
CREATE INDEX IF NOT EXISTS reports_started_at_idx ON reports (started_at);
";

// ---------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------

/// One report as the interface writes it. `details` is a list of human-readable
/// lines (moved paths, skip reasons, failures); it is stored as JSON and read
/// back tolerantly.
#[derive(uniffi::Record, Clone, Debug)]
pub struct NewHistoryRecord {
    pub section: String,
    pub status: String,
    pub started_at: String,
    pub finished_at: Option<String>,
    pub item_count: u32,
    pub total_bytes: i64,
    pub applied_count: u32,
    pub skipped_count: u32,
    pub failed_count: u32,
    pub message: Option<String>,
    pub details: Vec<String>,
}

/// One stored report, identified by its row id.
#[derive(uniffi::Record, Clone, Debug)]
pub struct HistoryRecord {
    pub id: i64,
    pub section: String,
    pub status: String,
    pub started_at: String,
    pub finished_at: Option<String>,
    pub item_count: u32,
    pub total_bytes: i64,
    pub applied_count: u32,
    pub skipped_count: u32,
    pub failed_count: u32,
    pub message: Option<String>,
    pub details: Vec<String>,
}

// ---------------------------------------------------------------------------
// Store
// ---------------------------------------------------------------------------

/// The local history database. Every method takes the connection lock, so the
/// object is safe to share; a poisoned lock surfaces as [`MoleError::Storage`]
/// instead of a panic.
#[derive(uniffi::Object)]
pub struct HistoryStore {
    connection: Mutex<Connection>,
}

#[uniffi::export]
impl HistoryStore {
    /// Open (creating it when absent) the database at `path`, which must be
    /// absolute. The parent directory is created when missing.
    #[uniffi::constructor]
    pub fn new(path: String) -> Result<Arc<Self>, MoleError> {
        if path.is_empty() || !Path::new(&path).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the history database path must be absolute".to_owned(),
            });
        }
        if let Some(parent) = Path::new(&path).parent() {
            fs::create_dir_all(parent).map_err(|error| MoleError::Storage {
                detail: format!("{}: {error}", parent.display()),
            })?;
        }
        let connection = Connection::open(&path)
            .map_err(|error| MoleError::Storage {
                detail: format!("{}: {error}", Path::new(&path).display()),
            })?;
        connection
            .execute_batch(SCHEMA)
            .map_err(|error| MoleError::Storage {
                detail: format!("schema: {error}"),
            })?;
        Ok(Arc::new(Self {
            connection: Mutex::new(connection),
        }))
    }

    /// Insert one report and return its row id.
    pub fn record(&self, record: NewHistoryRecord) -> Result<i64, MoleError> {
        let connection = self.locked()?;
        let details = serde_json::to_string(&record.details).map_err(|error| MoleError::Storage {
            detail: error.to_string(),
        })?;
        connection
            .execute(
                "INSERT INTO reports
                    (section, status, started_at, finished_at, item_count, total_bytes,
                     applied_count, skipped_count, failed_count, message, details_json)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
                rusqlite::params![
                    record.section,
                    record.status,
                    record.started_at,
                    record.finished_at,
                    record.item_count,
                    record.total_bytes,
                    record.applied_count,
                    record.skipped_count,
                    record.failed_count,
                    record.message,
                    details,
                ],
            )
            .map_err(|error| MoleError::Storage {
                detail: error.to_string(),
            })?;
        Ok(connection.last_insert_rowid())
    }

    /// The most recent reports, newest first. A limit below one returns none.
    pub fn recent(&self, limit: i64) -> Result<Vec<HistoryRecord>, MoleError> {
        let connection = self.locked()?;
        let mut statement = connection
            .prepare(
                "SELECT id, section, status, started_at, finished_at, item_count, total_bytes,
                        applied_count, skipped_count, failed_count, message, details_json
                 FROM reports
                 ORDER BY started_at DESC, id DESC
                 LIMIT ?1",
            )
            .map_err(|error| MoleError::Storage {
                detail: error.to_string(),
            })?;
        let rows = statement
            .query_map(rusqlite::params![limit.max(0)], |row| {
                Ok(HistoryRecord {
                    id: row.get("id")?,
                    section: row.get("section")?,
                    status: row.get("status")?,
                    started_at: row.get("started_at")?,
                    finished_at: row.get("finished_at")?,
                    item_count: row.get::<_, i64>("item_count")?.max(0) as u32,
                    total_bytes: row.get("total_bytes")?,
                    applied_count: row.get::<_, i64>("applied_count")?.max(0) as u32,
                    skipped_count: row.get::<_, i64>("skipped_count")?.max(0) as u32,
                    failed_count: row.get::<_, i64>("failed_count")?.max(0) as u32,
                    message: row.get("message")?,
                    details: decode_details(row.get::<_, Option<String>>("details_json")?),
                })
            })
            .map_err(|error| MoleError::Storage {
                detail: error.to_string(),
            })?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(|error| MoleError::Storage {
                detail: error.to_string(),
            })
    }

    /// Delete every locally stored report. Mole's own history is untouched.
    pub fn clear(&self) -> Result<(), MoleError> {
        let connection = self.locked()?;
        connection
            .execute("DELETE FROM reports", [])
            .map_err(|error| MoleError::Storage {
                detail: error.to_string(),
            })?;
        Ok(())
    }
}

impl HistoryStore {
    fn locked(&self) -> Result<std::sync::MutexGuard<'_, Connection>, MoleError> {
        self.connection.lock().map_err(|_| MoleError::Storage {
            detail: "the history database lock was poisoned".to_owned(),
        })
    }
}

/// Broken or absent detail JSON degrades to an empty list instead of a panic.
fn decode_details(stored: Option<String>) -> Vec<String> {
    stored
        .and_then(|text| serde_json::from_str::<Vec<String>>(&text).ok())
        .unwrap_or_default()
}

// ---------------------------------------------------------------------------
// Mole's own history
// ---------------------------------------------------------------------------

/// Run `mo history --json --limit 20` and return its ANSI-free stdout. A
/// non-zero exit becomes [`MoleError::Failed`] with the CLI's own detail.
#[uniffi::export(async_runtime = "tokio")]
pub async fn read_mole_history(executable: String) -> Result<String, MoleError> {
    if !Path::new(&executable).is_absolute() {
        return Err(MoleError::RelativePath);
    }

    let mut command = Command::new(executable);
    command
        .args(["history", "--json", "--limit", "20"])
        .env("PATH", CHILD_PATH)
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let output = timeout(Duration::from_secs(HISTORY_TIMEOUT_SECS), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(launch_error)?;

    if !output.status.success() {
        let stderr = strip_ansi(&String::from_utf8_lossy(&output.stderr));
        let stdout = strip_ansi(&String::from_utf8_lossy(&output.stdout));
        let detail = if stderr.trim().is_empty() {
            stdout.trim().to_owned()
        } else {
            stderr.trim().to_owned()
        };
        return Err(MoleError::Failed {
            status: output.status.to_string(),
            detail,
        });
    }

    Ok(strip_ansi(&String::from_utf8_lossy(&output.stdout)))
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-history-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn record(section: &str, status: &str, started: &str) -> NewHistoryRecord {
        NewHistoryRecord {
            section: section.to_owned(),
            status: status.to_owned(),
            started_at: started.to_owned(),
            finished_at: Some(started.to_owned()),
            item_count: 3,
            total_bytes: 127_000,
            applied_count: 1,
            skipped_count: 1,
            failed_count: 1,
            message: Some("fixture message".to_owned()),
            details: vec!["moved: /a".to_owned(), "skipped: /b — reason".to_owned()],
        }
    }

    /// A written report reads back with every field intact, details included.
    #[test]
    fn record_roundtrip() {
        let dir = scratch("roundtrip");
        let db = dir.join("nested").join("history.sqlite3");
        let store = HistoryStore::new(db.to_string_lossy().into_owned()).expect("open");

        let id = store.record(record("clean", "applied", "2026-12-22T10:00:00Z")).expect("record");
        assert!(id > 0, "the row id is returned");

        let recent = store.recent(10).expect("recent");
        assert_eq!(recent.len(), 1);
        let stored = &recent[0];
        assert_eq!(stored.id, id);
        assert_eq!(stored.section, "clean");
        assert_eq!(stored.status, "applied");
        assert_eq!(stored.started_at, "2026-12-22T10:00:00Z");
        assert_eq!(stored.finished_at.as_deref(), Some("2026-12-22T10:00:00Z"));
        assert_eq!(stored.item_count, 3);
        assert_eq!(stored.total_bytes, 127_000);
        assert_eq!(stored.applied_count, 1);
        assert_eq!(stored.skipped_count, 1);
        assert_eq!(stored.failed_count, 1);
        assert_eq!(stored.message.as_deref(), Some("fixture message"));
        assert_eq!(stored.details, vec!["moved: /a".to_owned(), "skipped: /b — reason".to_owned()]);
        let _ = fs::remove_dir_all(&dir);
    }

    /// `recent` returns the newest first and honours the limit; a negative or
    /// zero limit returns none.
    #[test]
    fn recent_orders_and_limits() {
        let dir = scratch("limit");
        let store = HistoryStore::new(dir.join("history.sqlite3").to_string_lossy().into_owned())
            .expect("open");
        for index in 0..5 {
            store
                .record(record("clean", "preview", &format!("2026-12-22T10:0{index}:00Z")))
                .expect("record");
        }
        let recent = store.recent(2).expect("recent");
        assert_eq!(recent.len(), 2);
        assert_eq!(recent[0].started_at, "2026-12-22T10:04:00Z", "newest first");
        assert_eq!(recent[1].started_at, "2026-12-22T10:03:00Z");
        assert!(store.recent(0).expect("zero limit").is_empty());
        assert!(store.recent(-1).expect("negative limit").is_empty());
        assert_eq!(store.recent(100).expect("all").len(), 5);
        let _ = fs::remove_dir_all(&dir);
    }

    /// `clear` empties the local history without touching the schema.
    #[test]
    fn clear_empties_the_store() {
        let dir = scratch("clear");
        let store = HistoryStore::new(dir.join("history.sqlite3").to_string_lossy().into_owned())
            .expect("open");
        store.record(record("clean", "preview", "2026-12-22T10:00:00Z")).expect("record");
        store.clear().expect("clear");
        assert!(store.recent(10).expect("recent").is_empty());
        // The store keeps working after a clear.
        store.record(record("clean", "preview", "2026-12-22T11:00:00Z")).expect("record after clear");
        assert_eq!(store.recent(10).expect("recent").len(), 1);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Broken or absent detail JSON degrades to an empty list, never a panic.
    #[test]
    fn broken_details_do_not_panic() {
        let dir = scratch("broken");
        let db = dir.join("history.sqlite3");
        let db_str = db.to_string_lossy().into_owned();
        {
            let store = HistoryStore::new(db_str.clone()).expect("open");
            store.record(record("clean", "preview", "2026-12-22T10:00:00Z")).expect("record");
        }
        // Corrupt the stored JSON by hand, then read it back.
        let connection = Connection::open(&db).expect("direct open");
        connection
            .execute("UPDATE reports SET details_json = '{not json'", [])
            .expect("corrupt");
        connection
            .execute("INSERT INTO reports (section, status, started_at, details_json)
                      VALUES ('clean', 'failed', '2026-12-22T11:00:00Z', NULL)", [])
            .expect("null details");
        connection
            .execute("INSERT INTO reports (section, status, started_at, details_json)
                      VALUES ('clean', 'failed', '2026-12-22T12:00:00Z', '{\"a\": 1}')", [])
            .expect("object details");
        drop(connection);

        let store = HistoryStore::new(db_str).expect("reopen");
        let recent = store.recent(10).expect("recent");
        assert_eq!(recent.len(), 3);
        for entry in &recent {
            assert!(entry.details.is_empty(), "broken details degrade to empty: {:?}", entry.details);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Storage problems surface as typed `Storage` errors: a relative path is
    /// rejected before IO, and a database path that is not a database fails on
    /// the schema step.
    #[test]
    fn storage_errors_are_typed() {
        assert!(matches!(HistoryStore::new("relative.sqlite3".to_owned()),
                         Err(MoleError::InvalidPath { .. })));
        assert!(matches!(HistoryStore::new(String::new()),
                         Err(MoleError::InvalidPath { .. })));

        let dir = scratch("storage");
        let not_a_db = dir.join("plain.txt");
        fs::write(&not_a_db, b"this is not sqlite").expect("write");
        assert!(matches!(
            HistoryStore::new(not_a_db.to_string_lossy().into_owned()),
            Err(MoleError::Storage { .. })
        ));
        let _ = fs::remove_dir_all(&dir);
    }

    /// The history export runs `history --json --limit 20` and returns the
    /// ANSI-free stdout; a non-zero exit carries the CLI's detail.
    #[tokio::test]
    async fn reads_mole_history() {
        let dir = scratch("mole-history");
        let argv_file = dir.join("argv");
        let script_path = dir.join("fake-mo");
        fs::write(
            &script_path,
            format!(
                "#!/bin/sh\n[ \"$1\" = \"history\" ] && [ \"$2\" = \"--json\" ] && [ \"$3\" = \"--limit\" ] && [ \"$4\" = \"20\" ] || exit 2\nprintf '%s %s %s %s' \"$1\" \"$2\" \"$3\" \"$4\" > \"{}\"\nprintf '\\033[32m{{\"logs\":{{}},\"limit\":20,\"sessions\":[],\"deletions\":[]}}\\033[0m\\n'\n",
                argv_file.to_string_lossy()
            ),
        )
        .expect("write script");
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&script_path, fs::Permissions::from_mode(0o755)).expect("chmod");
        let script = script_path.to_string_lossy().into_owned();

        let text = read_mole_history(script.clone()).await.expect("history reads");
        assert!(text.contains("\"sessions\""), "the JSON arrives: {text}");
        assert!(!text.contains('\u{1b}'), "ANSI is stripped");
        assert_eq!(fs::read_to_string(&argv_file).expect("argv"), "history --json --limit 20");

        let fail_path = dir.join("fail-mo");
        fs::write(&fail_path, "#!/bin/sh\nprintf 'no history here\\n' >&2\nexit 1\n").expect("write");
        fs::set_permissions(&fail_path, fs::Permissions::from_mode(0o755)).expect("chmod");
        match read_mole_history(fail_path.to_string_lossy().into_owned()).await {
            Err(MoleError::Failed { detail, .. }) => assert_eq!(detail, "no history here"),
            other => panic!("expected Failed, got {other:?}"),
        }

        assert!(matches!(read_mole_history("relative/mo".to_owned()).await,
                         Err(MoleError::RelativePath)));
        let _ = fs::remove_dir_all(&dir);
    }

    /// A missing absolute executable is a typed `NotFound` before any history
    /// is read: the spawn fails, and the call neither panics nor hangs.
    #[tokio::test]
    async fn missing_executable_is_not_found() {
        let dir = scratch("missing-exec");
        let missing = dir.join("no-such-mo").to_string_lossy().into_owned();
        match read_mole_history(missing).await {
            Err(MoleError::NotFound) => {}
            other => panic!("expected NotFound, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }
}