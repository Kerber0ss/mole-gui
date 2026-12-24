//! Disk analysis from `mo analyze --json PATH`.
//!
//! The CLI reports one level per invocation, so the interface scans one level
//! per click instead of walking the tree itself. Rust owns the child process:
//! argv array without a shell, a controlled PATH, `kill_on_drop`, a timeout and
//! cancellation through a watch channel that kills the child. stdout is parsed
//! as a single JSON object; unknown fields are ignored and a broken payload
//! becomes a typed [`MoleError::Parse`] instead of a panic.

use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use serde::Deserialize;
use tokio::{process::Command, sync::watch, time::timeout};

use crate::{strip_ansi, MoleError};

/// Homebrew and the system paths Mole needs to discover `brew` and tools.
const CHILD_PATH: &str = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
/// The default bound of a single-level scan. The interface picks the bound per
/// scan through `scan`'s `timeout_secs`: a standard location keeps the short
/// default, a user-chosen path — a whole volume or a deep home — passes the
/// long one. `0` falls back to this constant.
const SCAN_TIMEOUT_SECS: u64 = 180;

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// Whether Mole could read everything it reported on.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScanStatus {
    /// Everything in scope was read.
    Complete,
    /// Some items were skipped or unreadable; the interface says so.
    Partial,
    /// The item itself could not be read at all (for example a folder without
    /// access); its size carries no information.
    Unavailable,
}

/// One entry of a scanned directory. Mole reports a single level: directories
/// carry the size of their whole subtree, which is what makes the treemap
/// meaningful. A size of `nil` is unknown (a negative service value or a
/// missing field), never an error.
#[derive(uniffi::Record, Clone, Debug)]
pub struct AnalyzeEntry {
    pub name: String,
    pub path: String,
    pub size: Option<i64>,
    pub is_dir: bool,
    pub scan_status: ScanStatus,
    /// ISO8601 access time; Mole reports it for files only.
    pub last_access: Option<String>,
    pub insight: bool,
}

/// One `mo analyze --json PATH` result.
#[derive(uniffi::Record, Clone, Debug)]
pub struct AnalyzeDirectory {
    pub path: String,
    pub scan_status: ScanStatus,
    /// True for the machine overview (`mo analyze` without a path).
    pub overview: bool,
    pub total_size: Option<i64>,
    pub duration_ms: Option<i64>,
    pub entries: Vec<AnalyzeEntry>,
}

/// Runs one `mo analyze --json PATH` scan and cancels it on demand.
///
/// Each scan gets its own scanner object, so cancelling one never poisons the
/// next: `cancel()` latches the watch channel and the running child is killed
/// when the scan future is dropped (`kill_on_drop`).
#[derive(uniffi::Object)]
pub struct AnalyzeScanner {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl AnalyzeScanner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    /// Cancel the running scan. The child is killed and `scan` returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Scan one directory level. Both paths must be absolute. `timeout_secs`
    /// bounds the child process: the interface passes the bound its scan
    /// deserves (a standard location the short one, a chosen path the long
    /// one); `0` falls back to [`SCAN_TIMEOUT_SECS`].
    pub async fn scan(&self, executable: String, path: String,
                      timeout_secs: u32) -> Result<AnalyzeDirectory, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if path.is_empty() || !Path::new(&path).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the analyze path must be absolute".to_owned(),
            });
        }

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the scan future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_analyze(&executable, &path, timeout_secs) => result,
        }
    }
}

// ---------------------------------------------------------------------------
// Child process
// ---------------------------------------------------------------------------

async fn run_analyze(executable: &str, path: &str,
                     timeout_secs: u32) -> Result<AnalyzeDirectory, MoleError> {
    // The filesystem root is the CLI's machine-wide overview (`mo analyze`
    // without a path, B6): walking `/` entry by entry takes minutes, while
    // the overview — the same data behind the breadcrumb root — takes tens of
    // seconds. Every other level stays one `mo analyze --json PATH` call.
    let args: &[&str] = if path == "/" {
        &["analyze", "--json"]
    } else {
        &["analyze", "--json", path]
    };
    let mut command = Command::new(executable);
    command
        .args(args)
        .env("PATH", CHILD_PATH)
        .stdin(Stdio::null())
        .kill_on_drop(true);

    // The analyzer's stdout goes to a regular file, never a pipe: `analyze-go`
    // takes its slow per-entry path when stdout is a FIFO (a home scan ran
    // 5+ minutes into a pipe and seconds into a file, measured 2026-12-24).
    let out_path = scratch_path("out");
    let err_path = scratch_path("err");
    let out_file = std::fs::File::create(&out_path).map_err(launch_error)?;
    let err_file = std::fs::File::create(&err_path).map_err(launch_error)?;
    command
        .stdout(Stdio::from(out_file))
        .stderr(Stdio::from(err_file));

    let bound = if timeout_secs == 0 {
        SCAN_TIMEOUT_SECS
    } else {
        u64::from(timeout_secs)
    };
    let status = match timeout(Duration::from_secs(bound), command.status()).await {
        Ok(result) => result.map_err(launch_error)?,
        Err(_) => {
            let _ = std::fs::remove_file(&out_path);
            let _ = std::fs::remove_file(&err_path);
            return Err(MoleError::TimedOut);
        }
    };
    let stdout_bytes = std::fs::read(&out_path).unwrap_or_default();
    let stderr_bytes = std::fs::read(&err_path).unwrap_or_default();
    let _ = std::fs::remove_file(&out_path);
    let _ = std::fs::remove_file(&err_path);

    if !status.success() {
        // In multi-path mode Mole also prints a JSONL error object for the
        // failing path; prefer its detail over whatever stderr carries.
        let stdout_text = String::from_utf8_lossy(&stdout_bytes);
        return Err(MoleError::Failed {
            status: status.to_string(),
            detail: failure_detail(&stdout_text, &String::from_utf8_lossy(&stderr_bytes)),
        });
    }

    // The record is JSON: parse the bytes strictly instead of replacing
    // invalid UTF-8 with U+FFFD, which would corrupt names and paths.
    let stdout_text = String::from_utf8(stdout_bytes).map_err(|error| MoleError::Parse {
        detail: format!("Mole returned invalid UTF-8 on stdout: {error}"),
    })?;
    parse_analyze_output(&stdout_text, path)
}

/// A unique scratch path of one analyze child, in the system temp directory.
fn scratch_path(tag: &str) -> std::path::PathBuf {
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let counter = COUNTER.fetch_add(1, Ordering::SeqCst);
    std::env::temp_dir().join(format!(
        "mole-analyze-{}-{tag}-{counter}.log",
        std::process::id()
    ))
}

/// The detail of a failed Mole run: the `error` field of a stdout JSON object
/// when present, otherwise the (ANSI-free) stderr text.
fn failure_detail(stdout: &str, stderr: &str) -> String {
    if let Ok(raw) = serde_json::from_str::<RawAnalyze>(stdout.trim()) {
        if let Some(detail) = raw.error.filter(|detail| !detail.is_empty()) {
            return strip_ansi(&detail).trim().to_owned();
        }
    }
    strip_ansi(stderr).trim().to_owned()
}

fn launch_error(error: std::io::Error) -> MoleError {
    if error.kind() == std::io::ErrorKind::NotFound {
        MoleError::NotFound
    } else {
        MoleError::Launch {
            detail: error.to_string(),
        }
    }
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawAnalyze {
    scan_status: Option<String>,
    path: Option<String>,
    overview: Option<bool>,
    entries: Option<Vec<RawEntry>>,
    /// Upstream reports int64; a negative value is a service placeholder.
    total_size: Option<i64>,
    duration_ms: Option<i64>,
    /// Present on the JSONL error objects Mole emits in multi-path mode.
    error: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawEntry {
    scan_status: Option<String>,
    name: Option<String>,
    path: Option<String>,
    /// Upstream reports int64; pending entries carry -1.
    size: Option<i64>,
    is_dir: Option<bool>,
    last_access: Option<String>,
    insight: Option<bool>,
}

/// Parse the stdout of one `mo analyze --json PATH` invocation: a single JSON
/// object. Unknown fields are ignored, missing fields fall back safely, and a
/// payload that is not one object becomes [`MoleError::Parse`]. `requested_path`
/// fills in a missing `path` so the record always names what was scanned.
pub fn parse_analyze_output(text: &str, requested_path: &str) -> Result<AnalyzeDirectory, MoleError> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(MoleError::Parse {
            detail: "Mole returned no analyze output".to_owned(),
        });
    }

    let raw: RawAnalyze = serde_json::from_str(trimmed)
        .map_err(|error| MoleError::Parse {
            detail: error.to_string(),
        })?;

    // A JSONL error object (multi-path mode): Mole reports the per-path failure.
    if let Some(detail) = raw.error.filter(|detail| !detail.is_empty()) {
        return Err(MoleError::Failed {
            status: "1".to_owned(),
            detail: strip_ansi(&detail).trim().to_owned(),
        });
    }

    let path = raw
        .path
        .filter(|path| !path.is_empty())
        .unwrap_or_else(|| requested_path.to_owned());
    let entries = raw
        .entries
        .unwrap_or_default()
        .into_iter()
        .filter_map(convert_entry)
        .collect();

    Ok(AnalyzeDirectory {
        path,
        scan_status: scan_status_of(raw.scan_status.as_deref()),
        overview: raw.overview.unwrap_or(false),
        total_size: non_negative(raw.total_size),
        duration_ms: non_negative(raw.duration_ms),
        entries,
    })
}

/// Only the literal `"complete"` counts as complete and `"unavailable"` marks
/// an unreadable item; a missing or unknown status is reported as partial so
/// the interface stays honest.
fn scan_status_of(value: Option<&str>) -> ScanStatus {
    match value {
        Some("complete") => ScanStatus::Complete,
        Some("unavailable") => ScanStatus::Unavailable,
        _ => ScanStatus::Partial,
    }
}

/// Negative sizes and durations are service placeholders, not measurements.
fn non_negative(value: Option<i64>) -> Option<i64> {
    value.filter(|value| *value >= 0)
}

/// An entry without a name or a path carries no identity the interface could
/// use or show; `None` drops it instead of filling empty strings, which would
/// duplicate identifiers and reach the UI.
fn convert_entry(raw: RawEntry) -> Option<AnalyzeEntry> {
    let name = raw.name.filter(|name| !name.is_empty())?;
    let path = raw.path.filter(|path| !path.is_empty())?;
    Some(AnalyzeEntry {
        name,
        path,
        size: non_negative(raw.size),
        is_dir: raw.is_dir.unwrap_or(false),
        scan_status: scan_status_of(raw.scan_status.as_deref()),
        last_access: raw.last_access.filter(|value| !value.is_empty()),
        insight: raw.insight.unwrap_or(false),
    })
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::PermissionsExt, path::PathBuf};

    fn fixture(name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../docs/cli-fixtures/1.77.0")
            .join(name)
    }

    /// A uniquely named scratch directory for the process-launching tests.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-analyze-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn write_script(dir: &PathBuf, name: &str, body: &str) -> String {
        let path = dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write script");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod script");
        path.to_string_lossy().into_owned()
    }

    /// An unreadable item is reported as unavailable with a zero size, pending
    /// service entries carry -1 (unknown, not an error), and a missing total is
    /// simply absent.
    #[test]
    fn parses_unavailable_status_and_signed_sizes() {
        let text = fs::read_to_string(fixture("analyze-unavailable.jsonl"))
            .expect("fixture readable");
        let mut lines = text.lines().filter(|line| !line.trim().is_empty());

        let directory = parse_analyze_output(lines.next().expect("first line"), "/fallback")
            .expect("first object parses");
        assert_eq!(directory.scan_status, ScanStatus::Partial);
        let locked = &directory.entries[0];
        assert_eq!(locked.name, "locked");
        assert_eq!(locked.scan_status, ScanStatus::Unavailable);
        assert_eq!(locked.size, Some(0));
        let pending = &directory.entries[1];
        assert_eq!(pending.scan_status, ScanStatus::Complete);
        assert_eq!(pending.size, None, "a negative size is unknown, not a parse error");
        assert_eq!(directory.total_size, Some(100));

        let no_total = parse_analyze_output(lines.next().expect("second line"), "/fallback")
            .expect("second object parses");
        assert!(no_total.total_size.is_none());
        assert_eq!(no_total.scan_status, ScanStatus::Complete);

        // Entries without a name or a path carry no identity and are dropped;
        // a negative duration is unknown, like a negative size.
        let no_identity = parse_analyze_output(lines.next().expect("third line"), "/fallback")
            .expect("third object parses");
        assert_eq!(no_identity.entries.len(), 1,
                   "only the entry with both a name and a path survives");
        assert_eq!(no_identity.entries[0].name, "kept");
        assert_eq!(no_identity.duration_ms, None,
                   "a negative duration is unknown, not an error");
    }

    /// A failed run prefers the error object on stdout over stderr.
    #[test]
    fn failure_detail_prefers_stdout_error_object() {
        let stdout = r#"{"path":"/x","error":"stat /x: no such file or directory"}"#;
        assert_eq!(
            failure_detail(stdout, "some stderr noise"),
            "stat /x: no such file or directory"
        );
        assert_eq!(failure_detail("not json", "\u{1b}[31mred\u{1b}[0m\n"), "red");
    }

    /// The fixtures are JSONL (one object per path); each line parses on its
    /// own. The first line is a full directory result, the second an empty one.
    #[test]
    fn parses_successful_analyze_fixtures() {
        let text = fs::read_to_string(fixture("analyze.jsonl")).expect("fixture readable");
        let mut lines = text.lines().filter(|line| !line.trim().is_empty());

        let directory = parse_analyze_output(lines.next().expect("first line"), "/fallback")
            .expect("first object parses");
        assert_eq!(directory.path, "/Users/example/Папка A");
        assert!(!directory.overview);
        assert_eq!(directory.scan_status, ScanStatus::Complete);
        assert_eq!(directory.total_size, Some(4096));
        assert_eq!(directory.duration_ms, Some(101));
        assert_eq!(directory.entries.len(), 1);
        let entry = &directory.entries[0];
        assert_eq!(entry.name, "file.txt");
        assert_eq!(entry.path, "/Users/example/Папка A/file.txt");
        assert_eq!(entry.size, Some(4096));
        assert!(!entry.is_dir);
        assert_eq!(entry.scan_status, ScanStatus::Complete);
        assert_eq!(entry.last_access.as_deref(), Some("2026-12-21T18:32:25Z"));
        assert!(!entry.insight);

        let empty = parse_analyze_output(lines.next().expect("second line"), "/fallback")
            .expect("second object parses");
        assert_eq!(empty.path, "/Users/example/Empty");
        assert!(empty.entries.is_empty());
        assert_eq!(empty.total_size, Some(0));
        assert!(lines.next().is_none(), "the fixture has two objects");
    }

    /// The missing-path fixture is a JSONL error object: it maps to a failed
    /// Mole run carrying the CLI's own detail, not to a parse error.
    #[test]
    fn parses_missing_path_error_object() {
        let text = fs::read_to_string(fixture("analyze-missing.jsonl"))
            .expect("fixture readable");
        let line = text.lines().next().expect("first line");
        match parse_analyze_output(line, "/fallback") {
            Err(MoleError::Failed { detail, .. }) => {
                assert!(
                    detail.contains("no such file or directory"),
                    "unexpected detail: {detail}"
                );
            }
            other => panic!("expected MoleError::Failed, got {other:?}"),
        }
    }

    /// Broken payloads become a typed parse error instead of a panic; two
    /// concatenated objects are not one object and must be rejected too.
    #[test]
    fn rejects_broken_json_without_panicking() {
        for bad in [
            "",
            "   ",
            "not json",
            "{\"scan_status\":",
            "[1,2,3]",
            "{\"path\":\"/a\"}{\"path\":\"/b\"}",
        ] {
            assert!(
                matches!(parse_analyze_output(bad, "/p"), Err(MoleError::Parse { .. })),
                "expected a parse error for {bad:?}"
            );
        }
    }

    /// Unknown top-level and entry fields (Mole also emits `total_files` and
    /// `large_files`) are ignored, and every missing field falls back safely.
    #[test]
    fn tolerates_unknown_and_missing_fields() {
        let rich = r#"{"scan_status":"partial","path":"/x","overview":true,
            "entries":[{"name":"n","path":"/x/n","size":7,"is_dir":true,
            "scan_status":"partial","insight":true,"future_field":{"a":[1]}}],
            "total_size":7,"duration_ms":3,"total_files":1,"surprise":42}"#;
        let directory = parse_analyze_output(rich, "/requested").expect("parses");
        assert_eq!(directory.path, "/x");
        assert!(directory.overview);
        assert_eq!(directory.scan_status, ScanStatus::Partial);
        assert_eq!(directory.entries.len(), 1);
        assert!(directory.entries[0].insight);
        assert_eq!(directory.entries[0].scan_status, ScanStatus::Partial);

        let sparse = parse_analyze_output(r#"{"entries":[]}"#, "/requested").expect("parses");
        assert_eq!(sparse.path, "/requested");
        assert_eq!(sparse.scan_status, ScanStatus::Partial);
        assert!(sparse.total_size.is_none());
        assert!(sparse.duration_ms.is_none());
        assert!(!sparse.overview);
    }

    /// The locked-directory fixture shows the stderr Mole paints on failure;
    /// the captured detail must arrive free of escape sequences.
    #[test]
    fn strips_ansi_from_stderr_details() {
        let painted = "\u{1b}[31mfailed to scan directory: open /Users/example/Locked: \
                       permission denied\u{1b}[0m\n";
        let cleaned = strip_ansi(painted).trim().to_owned();
        assert_eq!(
            cleaned,
            "failed to scan directory: open /Users/example/Locked: permission denied"
        );

        let locked = fs::read_to_string(fixture("analyze-locked.stderr.txt")).expect("fixture");
        assert!(locked.contains("permission denied"));
        assert_eq!(strip_ansi(&locked).trim(), locked.trim());
    }

    /// stdout is parsed strictly: invalid UTF-8 becomes [`MoleError::Parse`]
    /// instead of silently replacing the broken bytes.
    #[tokio::test]
    async fn invalid_utf8_stdout_is_a_parse_error() {
        let dir = scratch("utf8");
        let script = write_script(&dir, "broken-utf8-mo", r#"printf '\377\376\000' "#);

        // `0` keeps the default bound: these stubs finish immediately.
        let error = AnalyzeScanner::new()
            .scan(script, "/somewhere".to_owned(), 0)
            .await
            .expect_err("invalid UTF-8 must not parse");
        assert!(matches!(error, MoleError::Parse { .. }), "got {error:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    /// End to end through the scanner object: the child receives `analyze
    /// --json PATH` as argv (no shell), and the fixture record comes back
    /// typed across the bridge.
    #[tokio::test]
    async fn scanner_passes_argv_and_parses_the_fixture() {
        let dir = scratch("argv");
        let fixture_line = fs::read_to_string(fixture("analyze.jsonl"))
            .expect("fixture readable")
            .lines()
            .next()
            .expect("first line")
            .to_owned();
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &format!(
                r#"[ "$1" = "analyze" ] || exit 2
[ "$2" = "--json" ] || exit 2
printf '%s' "$3" > "{argv_file}"
printf '%s\n' '{fixture_line}'"#
            ),
        );

        let result = AnalyzeScanner::new()
            .scan(script, "/Users/example/Папка A".to_owned(), 0)
            .await
            .expect("scan succeeds");
        assert_eq!(result.path, "/Users/example/Папка A");
        assert_eq!(result.entries[0].name, "file.txt");

        let recorded = fs::read_to_string(&argv_file).expect("argv file");
        assert_eq!(recorded, "/Users/example/Папка A");
        let _ = fs::remove_dir_all(&dir);
    }

    /// The child writes into a regular file, not a pipe: `analyze-go` falls
    /// back to a slow per-entry path on a FIFO (B6 follow-up). The stub exits
    /// non-zero when its stdout is a pipe.
    #[tokio::test]
    async fn child_stdout_is_a_regular_file() {
        let dir = scratch("stdout-file");
        let script = write_script(
            &dir,
            "fake-mo",
            r#"[ -p /dev/stdout ] && exit 9
printf '%s' '{"scan_status":"complete","path":"/x","overview":false,"entries":[]}'"#,
        );
        let result = AnalyzeScanner::new()
            .scan(script, "/x".to_owned(), 0)
            .await
            .expect("the scan runs with a file-backed stdout");
        assert_eq!(result.path, "/x");
        let _ = fs::remove_dir_all(&dir);
    }

    /// The root goes through the CLI's machine-wide overview (B6): no path
    /// argument, so the child is `mo analyze --json` — tens of seconds
    /// instead of the minutes a `/` walk takes.
    #[tokio::test]
    async fn root_scan_uses_the_machine_overview() {
        let dir = scratch("overview");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &format!(
                r#"[ "$1" = "analyze" ] || exit 2
[ "$2" = "--json" ] || exit 2
printf '%s' "$#" > "{argv_file}"
printf '%s' '{{"scan_status":"partial","path":"/","overview":true,"entries":[]}}'"#
            ),
        );
        let result = AnalyzeScanner::new()
            .scan(script, "/".to_owned(), 0)
            .await
            .expect("overview succeeds");
        assert!(result.overview, "the root result is the overview");
        assert_eq!(result.path, "/");
        let recorded = fs::read_to_string(&argv_file).expect("argv file");
        assert_eq!(recorded, "2", "no path argument for the root overview");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Cancelling kills the child: the scanner reports [`MoleError::Cancelled`]
    /// and the process Mole would have spawned is gone.
    #[tokio::test]
    async fn cancel_kills_the_child() {
        let dir = scratch("cancel");
        let pid_file = dir.join("pid");
        let script = write_script(
            &dir,
            "slow-mo",
            &format!(
                r#"printf '%s' "$$" > "{pid}"
exec /bin/sleep 30"#,
                pid = pid_file.to_string_lossy()
            ),
        );

        let scanner = AnalyzeScanner::new();
        let task_scanner = scanner.clone();
        let task = tokio::spawn(async move {
            task_scanner.scan(script, "/somewhere".to_owned(), 0).await
        });

        // Wait until the child has started and reported its PID.
        let pid = loop {
            if let Ok(text) = fs::read_to_string(&pid_file) {
                if let Ok(pid) = text.trim().parse::<i32>() {
                    break pid;
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        assert_eq!(
            unsafe { libc::kill(pid, 0) },
            0,
            "the child must be running before cancel"
        );

        scanner.cancel();
        assert!(matches!(task.await.expect("join"), Err(MoleError::Cancelled)));

        // The child is reaped; give the kill a moment and confirm it is gone.
        for _ in 0..50 {
            if unsafe { libc::kill(pid, 0) } == -1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "the child must be dead");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A missing absolute executable is a typed `NotFound` from the launch
    /// site: the spawn fails before the scan path matters, and the scan
    /// neither panics nor hangs.
    #[tokio::test]
    async fn missing_executable_is_not_found() {
        let dir = scratch("missing-exec");
        let missing = dir.join("no-such-mo").to_string_lossy().into_owned();
        match AnalyzeScanner::new().scan(missing, "/somewhere".to_owned(), 0).await {
            Err(MoleError::NotFound) => {}
            other => panic!("expected NotFound, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }
}