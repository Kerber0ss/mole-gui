//! Cleanup preview and apply from `mo clean` (PLAN.md 06.1).
//!
//! The dry-run preview (`mo clean --dry-run`) prints the human-readable text
//! to stdout and writes the machine-readable target list to
//! `$HOME/.config/mole/clean-list.txt`. This module runs the dry run (argv
//! array without a shell, controlled PATH, `kill_on_drop`, a timeout and
//! cancellation through a watch channel) and parses the exported list only
//! when this very run produced it: a list left over from an earlier run is
//! stale and is never shown as current. The whitelist file
//! (`$HOME/.config/mole/whitelist`) is read for display and managed one
//! pattern at a time without touching the rest of the file.
//!
//! The apply runs the CLI itself — one `mo clean`, no deletion in this code
//! (the 2026-12-22 decision): the GUI only confirms, Mole removes. The real
//! apply is blocked by a dev gate at its single spawn point (the
//! `destructive-clean` feature plus the `MOLE_GUI_CLEAN_APPLY` env token,
//! and `MOLE_GUI_ALLOW_REAL_MOLE` for the standard Homebrew paths); without
//! it nothing is spawned and no sudo dialog appears. The privileged preview
//! and the admin apply run through [`crate::sudo`]: one pty session carries
//! `sudo -v` and `mo clean`, so the system dialog and the ticket share the
//! session the command is visible in. Every successful preview whose target
//! list is fresh issues a token; a stale list issues none and clears the
//! previous one — the apply accepts only the fresh token and spends it.

use std::{
    collections::HashSet,
    fs,
    path::Path,
    process::Stdio,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::{Duration, SystemTime},
};

use tokio::{io::AsyncReadExt, process::Command, sync::watch, time::timeout};

use crate::{launch_error, strip_ansi, sudo, MoleError, CHILD_PATH};

/// A full dry-run enumeration can be slow; bound it like the analyze scan.
const CLEAN_TIMEOUT_SECS: u64 = 180;
/// The privileged (system-section) preview waits for the sudo dialog inside
/// its pty session; give it the optimize preview budget.
const CLEAN_SYSTEM_TIMEOUT_SECS: u64 = 300;
/// The real `mo clean` apply really deletes and can be long; it gets the
/// large budget like the optimize apply.
const CLEAN_APPLY_TIMEOUT_SECS: u64 = 1800;
/// The relative location of the target-list export inside the home.
const CLEAN_LIST_SUFFIX: &str = ".config/mole/clean-list.txt";
/// The relative location of the whitelist inside the home.
const WHITELIST_SUFFIX: &str = ".config/mole/whitelist";

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// One cleanup target of the fresh `clean-list.txt` export.
///
/// `size_bytes` is the size behind the CLI's own mnemonic when it is one this
/// module understands (`0B`, `127KB`, `784.7MB`, `1.08GB`, `1TB`); an unknown
/// mnemonic (`1 dir`, empty) keeps its label and carries no bytes.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanItem {
    pub path: String,
    pub size_bytes: Option<i64>,
    pub size_label: String,
}

/// One `=== Category ===` group of the export. A category without items is
/// never published.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanCategory {
    pub name: String,
    pub items: Vec<CleanItem>,
}

/// One `mo clean --dry-run` preview.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanPreviewData {
    pub categories: Vec<CleanCategory>,
    /// Sum of the sizes the CLI understood; unknown sizes add nothing.
    pub total_bytes: i64,
    /// Every item of the fresh list, known or unknown size alike.
    pub item_count: u32,
    /// True only when this very run produced the list (the file appeared or
    /// its mtime changed and it could be read). A stale or unreadable list
    /// yields no categories at all.
    pub list_fresh: bool,
    /// The `# Potential cleanup: ...` line of the list, when present.
    pub summary: Option<String>,
    /// The ANSI-free dry-run text, kept even when the list is stale.
    pub stdout_text: String,
    /// Active (non-comment) whitelist patterns; an absent file is empty.
    pub whitelist: Vec<String>,
    /// The preview token this scan issued, empty when the target list was
    /// stale: [`CleanScanner::apply`] accepts only the fresh token this
    /// scanner issued for a list this very run produced, so a stale preview
    /// — or another scanner's — is rejected before anything spawns.
    pub preview_token: String,
    /// True when the CLI reported the system section in this preview
    /// («Admin access available, system preview included»); false when it
    /// reported «System caches need sudo» or said nothing about it.
    pub system_preview_included: bool,
}

/// The status of one `mo clean` apply, taken from the CLI's own summary
/// heading when it printed one.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum CleanApplyStatus {
    /// «Cleanup complete» — the CLI finished its run.
    Complete,
    /// Cancelled: the CLI's own heading, or the GUI stopped the session
    /// before it could report. What was removed stays removed.
    Cancelled,
    /// «Cleanup interrupted» — a signal ended the run, or the GUI's timeout
    /// stopped it: partial semantics.
    Interrupted,
    /// «Cleanup incomplete» — sections were skipped or a step failed.
    Incomplete,
    /// The CLI exited non-zero without a heading, or the session produced
    /// nothing to parse.
    Failed,
}

/// One `mo clean` apply: what the CLI reported, not what the GUI removed
/// (the GUI removes nothing — PLAN.md 06.1).
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanApplyData {
    pub status: CleanApplyStatus,
    /// The size the CLI printed behind «Removed: …» (`1.2GB`, possibly with
    /// a `+` suffix or «Partially measured»); `None` when no such line came.
    pub removed_label: Option<String>,
    /// The bytes behind that label when the mnemonic is one this module
    /// understands; `None` otherwise.
    pub removed_bytes: Option<i64>,
    /// The «· N items» count of the «Removed: …» line; 0 when absent.
    pub item_count: u32,
    /// True when the apply ran through the admin (pty sudo) session.
    pub admin: bool,
    /// The «Free space: …» line of the summary, when it came.
    pub summary: Option<String>,
    /// The ANSI-free output. A pty session merges stdout and stderr, so an
    /// admin apply keeps everything here and leaves `stderr_text` empty.
    pub stdout_text: String,
    /// The ANSI-free stderr of a non-pty apply; empty for a pty session.
    pub stderr_text: String,
    /// The child's exit code; `128 + signal` for the signals this module
    /// sends (a trapped SIGTERM surfaces as Mole's own code, e.g. 143), `-1`
    /// when the child could not be reaped.
    pub exit_code: i32,
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

/// Runs one `mo clean --dry-run` preview and cancels it on demand.
///
/// Each scan gets its own scanner object, so cancelling one never poisons the
/// next: `cancel()` latches the watch channel and the running child is killed
/// when the scan future is dropped (`kill_on_drop`). The scanner also owns
/// the preview token of its last successful scan with a fresh target list:
/// `apply` accepts only that token and spends it, so an apply always runs
/// against a preview this very scanner produced from a list this run
/// generated (PLAN.md 06.1: a fresh preview gates the apply). A stale scan
/// issues no token and clears the previous one.
#[derive(uniffi::Object)]
pub struct CleanScanner {
    cancelled: watch::Sender<bool>,
    /// The token the last successful scan with a fresh list issued; `None`
    /// before the first one, after a successful apply spent it, and after a
    /// stale scan cleared it.
    token: Mutex<Option<String>>,
    /// A monotonic counter mixed into every token, so two scans never share
    /// one even within the same clock tick.
    tokens_issued: AtomicU64,
}

#[uniffi::export(async_runtime = "tokio")]
impl CleanScanner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
            token: Mutex::new(None),
            tokens_issued: AtomicU64::new(0),
        })
    }

    /// Cancel the running scan. The child is killed and `scan` returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Run the dry run for `home` (absolute; the application passes the real
    /// `$HOME`, the tests pass an isolated one). The target list is compared
    /// before and after the run so only a list this run produced is parsed.
    pub async fn scan(&self, executable: String, home: String) -> Result<CleanPreviewData, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if home.is_empty() || !Path::new(&home).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the clean home must be absolute".to_owned(),
            });
        }

        // Freshness fingerprint of the export, taken before the CLI runs.
        let list_path = Path::new(&home).join(CLEAN_LIST_SUFFIX);
        let before = list_mtime(&list_path);

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the scan future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_clean(&executable, &home, before) => {
                result.map(|data| self.adopt_preview_token(data))
            }
        }
    }

    /// The same preview through a pty sudo session so the system section is
    /// included (PLAN.md 06.1): `sudo -v` raises the system dialog inside the
    /// session and the `mo clean --dry-run` that follows adopts the ticket —
    /// the CLI then prints «Admin access available, system preview included»
    /// and scans the system caches too.
    ///
    /// The list parsing, the freshness rule and the whitelist report are
    /// exactly the plain preview's; `system_preview_included` records what
    /// the CLI said about the system section. Like `scan`, a successful run
    /// issues a fresh token for a list this run produced and replaces the
    /// previous one; a stale list issues none.
    pub async fn scan_with_system(&self, executable: String, home: String) -> Result<CleanPreviewData, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if home.is_empty() || !Path::new(&home).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the clean home must be absolute".to_owned(),
            });
        }

        let list_path = Path::new(&home).join(CLEAN_LIST_SUFFIX);
        let before = list_mtime(&list_path);

        let cancelled = self.cancelled.subscribe();
        let result = run_clean_system(&executable, &home, before, cancelled).await;
        result.map(|data| self.adopt_preview_token(data))
    }

    /// Run the real `mo clean` against this scanner's fresh preview.
    ///
    /// `with_admin` chooses the mechanism: false runs Mole directly — the
    /// CLI adopts no sudo session from this process and skips the system
    /// section itself; true runs the pty sudo session (the system dialog,
    /// then `mo clean` inside the same session). `preview_token` must be the
    /// one a successful `scan`/`scan_with_system` of this scanner issued for
    /// a fresh target list and not yet spent; a stale, spent or empty token
    /// is [`MoleError::StalePreview`] and nothing spawns.
    ///
    /// The dev gate is checked at the single spawn point
    /// ([`run_apply`]): without the `destructive-clean` feature, the
    /// `MOLE_GUI_CLEAN_APPLY` env token (and `MOLE_GUI_ALLOW_REAL_MOLE` for
    /// the standard Homebrew paths) the call returns
    /// [`MoleError::ApplyDisabled`] — no process, no sudo dialog. A run that
    /// reached the CLI spends the token whatever it reported: a second apply
    /// needs a fresh preview. A cancellation before the spawn is
    /// [`MoleError::Cancelled`]; during the run the partial report comes back
    /// as data with a cancelled status.
    pub async fn apply(
        &self,
        executable: String,
        home: String,
        with_admin: bool,
        preview_token: String,
    ) -> Result<CleanApplyData, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if home.is_empty() || !Path::new(&home).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the clean home must be absolute".to_owned(),
            });
        }

        let fresh = {
            let slot = self.token.lock().unwrap_or_else(|error| error.into_inner());
            !preview_token.trim().is_empty()
                && slot.as_deref() == Some(preview_token.as_str())
        };
        if !fresh {
            return Err(MoleError::StalePreview);
        }

        let data =
            run_apply(&executable, &home, with_admin, self.cancelled.subscribe()).await?;
        // The CLI ran against this preview (whatever it reported): spend the
        // token — a second apply requires a fresh preview.
        if let Ok(mut slot) = self.token.lock() {
            *slot = None;
        }
        Ok(data)
    }

    /// Issue a fresh preview token for a list this run produced, store it as
    /// this scanner's current one and attach it to the preview data. A stale
    /// list confirms nothing the apply would run (the apply rescans from
    /// scratch), so it issues no token and clears the previous one: the
    /// apply stays closed ([`MoleError::StalePreview`]) until a fresh
    /// preview.
    fn adopt_preview_token(&self, mut data: CleanPreviewData) -> CleanPreviewData {
        let issued: Option<String> = if data.list_fresh {
            let counter = self.tokens_issued.fetch_add(1, Ordering::SeqCst);
            let nanos = SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .map(|since| since.as_nanos())
                .unwrap_or(0);
            Some(format!("{nanos}-{counter}"))
        } else {
            None
        };
        data.preview_token = issued.clone().unwrap_or_default();
        if let Ok(mut slot) = self.token.lock() {
            *slot = issued;
        }
        data
    }
}

// ---------------------------------------------------------------------------
// Child process
// ---------------------------------------------------------------------------

async fn run_clean(
    executable: &str,
    home: &str,
    before: Option<SystemTime>,
) -> Result<CleanPreviewData, MoleError> {
    let mut command = Command::new(executable);
    command
        .args(["clean", "--dry-run"])
        .env("PATH", CHILD_PATH)
        .env("HOME", home)
        .env("USER", std::env::var("USER").unwrap_or_default())
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let output = timeout(Duration::from_secs(CLEAN_TIMEOUT_SECS), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(launch_error)?;

    // The display text is kept in every outcome; on failure it also feeds the
    // error detail when stderr carries nothing.
    let stdout_text = strip_ansi(&String::from_utf8_lossy(&output.stdout));

    if !output.status.success() {
        let stderr = strip_ansi(&String::from_utf8_lossy(&output.stderr));
        let detail = if stderr.trim().is_empty() {
            stdout_text.trim().to_owned()
        } else {
            stderr.trim().to_owned()
        };
        return Err(MoleError::Failed {
            status: output.status.to_string(),
            detail,
        });
    }

    preview_from_session_text(&stdout_text, home, before)
}

/// The pty-sudo preview: `sudo -v` and `mo clean --dry-run` in one session
/// ([`crate::sudo`]), so the CLI adopts the ticket and scans the system
/// caches too. The captured text goes through the same freshness rule, list
/// parsing and whitelist report as the plain preview.
async fn run_clean_system(
    executable: &str,
    home: &str,
    before: Option<SystemTime>,
    mut cancelled: watch::Receiver<bool>,
) -> Result<CleanPreviewData, MoleError> {
    // Cancelled before the session starts: nothing is spawned, no dialog.
    if *cancelled.borrow_and_update() {
        return Err(MoleError::Cancelled);
    }

    let session = sudo::PtySession {
        argv: sudo::sudo_session_argv(
            executable,
            &["clean".to_owned(), "--dry-run".to_owned()],
        ),
        env: sudo::sudo_session_env(home),
        timeout: Duration::from_secs(CLEAN_SYSTEM_TIMEOUT_SECS),
    };
    let outcome = sudo::run_pty_session_async(session, cancelled).await?;
    if outcome.cancelled {
        return Err(MoleError::Cancelled);
    }
    if outcome.exit_code != 0 {
        // A pty session merges stdout and stderr: the text is the only detail.
        return Err(MoleError::Failed {
            status: format!("exit status: {}", outcome.exit_code),
            detail: outcome.text.trim().to_owned(),
        });
    }

    preview_from_session_text(&outcome.text, home, before)
}

/// Build the preview data from a successful run's display text: the
/// freshness rule for the target-list export, the list parsing and the
/// whitelist report. Shared by the plain and the privileged preview so both
/// behave identically apart from the session that produced the text.
fn preview_from_session_text(
    stdout_text: &str,
    home: &str,
    before: Option<SystemTime>,
) -> Result<CleanPreviewData, MoleError> {
    // Freshness: the list counts as produced by this run only when it did not
    // exist before and appeared, or its mtime changed. A file that appeared
    // but cannot be read is reported stale rather than falsely empty.
    let list_path = Path::new(home).join(CLEAN_LIST_SUFFIX);
    let after = list_mtime(&list_path);
    let fresh = match (before, after) {
        (None, Some(_)) => true,
        (Some(before), Some(after)) => after != before,
        _ => false,
    };

    let mut categories = Vec::new();
    let mut total_bytes = 0i64;
    let mut item_count = 0u32;
    let mut summary = None;
    // The freshness promise (see `list_fresh`): a list this run produced but
    // that cannot be read is reported stale rather than falsely empty — an
    // empty "fresh" preview would hide the problem from the interface.
    let mut list_fresh = fresh;
    if fresh {
        if let Ok(text) = fs::read_to_string(&list_path) {
            let parsed = parse_clean_list(&text);
            categories = parsed.categories;
            total_bytes = parsed.total_bytes;
            item_count = parsed.item_count;
            summary = parsed.summary;
        } else {
            list_fresh = false;
        }
    }

    let whitelist =
        read_whitelist(Path::new(home).join(WHITELIST_SUFFIX).to_string_lossy().into_owned())?;

    Ok(CleanPreviewData {
        categories,
        total_bytes,
        item_count,
        list_fresh,
        summary,
        stdout_text: stdout_text.to_owned(),
        whitelist,
        // The caller issues and stores the token (adopt_preview_token).
        preview_token: String::new(),
        system_preview_included: system_preview_included(stdout_text),
    })
}

/// The modification time of the list export, or `None` when it is absent.
fn list_mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).ok()?.modified().ok()
}

// ---------------------------------------------------------------------------
// The real apply
// ---------------------------------------------------------------------------

/// The dev gate of the real apply (PLAN.md 06.1), checked at the single
/// spawn point: the `destructive-clean` feature must be compiled in, the
/// `MOLE_GUI_CLEAN_APPLY` env token must be set, and for the standard
/// Homebrew Mole paths `MOLE_GUI_ALLOW_REAL_MOLE` must be set as well. Any
/// non-empty value counts; the documented convention is `=1`.
pub(crate) fn apply_gate_allows(executable: &str) -> bool {
    apply_gate_allows_with(executable, cfg!(feature = "destructive-clean"), |key| {
        std::env::var(key).ok()
    })
}

/// The gate as a pure decision, so the matrix is testable without the
/// process environment: `env` yields the raw value of a key (or `None`);
/// empty and whitespace-only values do not count as set.
pub(crate) fn apply_gate_allows_with(
    executable: &str,
    feature_on: bool,
    env: impl Fn(&str) -> Option<String>,
) -> bool {
    let set = |key: &str| {
        env(key)
            .is_some_and(|value| !value.trim().is_empty())
    };
    if !feature_on {
        return false;
    }
    if !set("MOLE_GUI_CLEAN_APPLY") {
        return false;
    }
    if is_standard_homebrew_mole(executable) && !set("MOLE_GUI_ALLOW_REAL_MOLE") {
        return false;
    }
    true
}

/// The executable sits at one of the two standard Homebrew locations: the
/// real Mole, so the extra `MOLE_GUI_ALLOW_REAL_MOLE` token is required.
fn is_standard_homebrew_mole(executable: &str) -> bool {
    executable == "/opt/homebrew/bin/mo" || executable == "/usr/local/bin/mo"
}

/// Whether the real `mo clean` apply is unlocked right now: the
/// `destructive-clean` feature compiled in and the `MOLE_GUI_CLEAN_APPLY`
/// env token set. The standard Homebrew paths additionally require
/// `MOLE_GUI_ALLOW_REAL_MOLE`, which is path-specific and enforced at the
/// spawn point; `apply` reports [`MoleError::ApplyDisabled`] when it is
/// missing there. The interface keeps the Apply button unavailable while
/// this is false.
#[uniffi::export]
pub fn clean_apply_available() -> bool {
    cfg!(feature = "destructive-clean")
        && std::env::var("MOLE_GUI_CLEAN_APPLY")
            .ok()
            .is_some_and(|value| !value.trim().is_empty())
}

/// The single spawn point of the real `mo clean` (PLAN.md 06.1): the gate is
/// checked here, before anything is created — without it no process exists
/// and no sudo dialog is shown. `with_admin` chooses the mechanism: the pty
/// sudo session (`sudo -v` and `mo clean` in one session) or a direct run
/// whose stdin is null (the CLI adopts no session from this process and
/// skips the system section itself). Both get [`CLEAN_APPLY_TIMEOUT_SECS`].
async fn run_apply(
    executable: &str,
    home: &str,
    with_admin: bool,
    mut cancelled: watch::Receiver<bool>,
) -> Result<CleanApplyData, MoleError> {
    if !apply_gate_allows(executable) {
        return Err(MoleError::ApplyDisabled);
    }
    // Cancelled before the spawn: nothing is created, nothing is deleted.
    if *cancelled.borrow_and_update() {
        return Err(MoleError::Cancelled);
    }

    if with_admin {
        let session = sudo::PtySession {
            argv: sudo::sudo_session_argv(executable, &["clean".to_owned()]),
            env: sudo::sudo_session_env(home),
            timeout: Duration::from_secs(CLEAN_APPLY_TIMEOUT_SECS),
        };
        let outcome = sudo::run_pty_session_async(session, cancelled).await?;
        // A pty session merges stdout and stderr into its one stream.
        Ok(apply_data_from_text(
            &outcome.text,
            "",
            outcome.exit_code,
            true,
            outcome.cancelled,
            outcome.timed_out,
        ))
    } else {
        run_apply_direct(executable, home, cancelled).await
    }
}

/// The direct (non-pty) apply: `mo clean` with piped stdout/stderr, stdin
/// null, the explicit HOME and the controlled PATH. The streams are read into
/// external buffers so a cancellation or timeout still delivers whatever the
/// CLI printed before it stopped; the child is stopped with SIGTERM first
/// (Mole traps it and reports) and SIGKILL after the two-second grace.
async fn run_apply_direct(
    executable: &str,
    home: &str,
    mut cancelled: watch::Receiver<bool>,
) -> Result<CleanApplyData, MoleError> {
    let user = crate::optimize::child_user(
        std::env::var("USER").ok(),
        std::env::var("LOGNAME").ok(),
        home,
    );
    let mut command = Command::new(executable);
    command
        .args(["clean"])
        .env("PATH", CHILD_PATH)
        .env("HOME", home)
        .env("USER", &user)
        .env("LOGNAME", &user)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = command.spawn().map_err(launch_error)?;
    let mut stdout_pipe = child.stdout.take().expect("piped stdout");
    let mut stderr_pipe = child.stderr.take().expect("piped stderr");

    let mut stdout_buf: Vec<u8> = Vec::new();
    let mut stderr_buf: Vec<u8> = Vec::new();
    let mut stdout_done = false;
    let mut stderr_done = false;
    let mut cancelled_seen = false;
    let mut timed_out = false;
    let deadline = tokio::time::sleep(Duration::from_secs(CLEAN_APPLY_TIMEOUT_SECS));
    tokio::pin!(deadline);

    while !(stdout_done && stderr_done) {
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|value| *value) => {
                cancelled_seen = true;
                break;
            }
            _ = &mut deadline => {
                timed_out = true;
                break;
            }
            read = stdout_pipe.read_buf(&mut stdout_buf), if !stdout_done => {
                match read {
                    Ok(0) | Err(_) => stdout_done = true,
                    Ok(_) => {}
                }
            }
            read = stderr_pipe.read_buf(&mut stderr_buf), if !stderr_done => {
                match read {
                    Ok(0) | Err(_) => stderr_done = true,
                    Ok(_) => {}
                }
            }
        }
    }

    let status = finish_apply_child(&mut child).await.map_err(launch_error)?;
    // A signal-ended child carries no code; the only signals this module
    // sends are SIGTERM (trapped by Mole, surfacing as its own code) and
    // SIGKILL — the shell convention for the latter is 128 + 9.
    let exit_code = status.code().unwrap_or(128 + 9);

    let stdout_text = strip_ansi(&String::from_utf8_lossy(&stdout_buf));
    let stderr_text = strip_ansi(&String::from_utf8_lossy(&stderr_buf));
    Ok(apply_data_from_text(
        &stdout_text,
        &stderr_text,
        exit_code,
        false,
        cancelled_seen,
        timed_out,
    ))
}

/// Reap the apply child: give it a moment to exit on its own (the streams
/// may already be closed), then stop it with SIGTERM and, after the
/// two-second grace, SIGKILL. Returns its exit status either way.
async fn finish_apply_child(
    child: &mut tokio::process::Child,
) -> std::io::Result<std::process::ExitStatus> {
    for _ in 0..10 {
        if let Some(status) = child.try_wait()? {
            return Ok(status);
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    // The child may already have been reaped by the runtime; only a live
    // child has an id to signal.
    if let Some(pid) = child.id() {
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGTERM) };
        for _ in 0..100 {
            if let Some(status) = child.try_wait()? {
                return Ok(status);
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        let _ = child.start_kill();
    }
    child.wait().await
}

/// Build the apply report from the CLI's text and the session's own facts.
/// The CLI's summary heading is authoritative when it printed one; otherwise
/// the GUI's cancel/timeout knowledge and the exit code decide.
fn apply_data_from_text(
    stdout_text: &str,
    stderr_text: &str,
    exit_code: i32,
    admin: bool,
    cancelled: bool,
    timed_out: bool,
) -> CleanApplyData {
    let parsed = parse_apply_summary(stdout_text);
    let status = parsed.status.unwrap_or(if cancelled {
        CleanApplyStatus::Cancelled
    } else if timed_out {
        CleanApplyStatus::Interrupted
    } else if exit_code != 0 {
        CleanApplyStatus::Failed
    } else {
        CleanApplyStatus::Complete
    });
    CleanApplyData {
        status,
        removed_label: parsed.removed_label,
        removed_bytes: parsed.removed_bytes,
        item_count: parsed.item_count,
        admin,
        summary: parsed.summary,
        stdout_text: stdout_text.to_owned(),
        stderr_text: stderr_text.to_owned(),
        exit_code,
    }
}

/// The outcome of parsing a `mo clean` apply report.
#[derive(Debug, Default)]
pub struct ParsedApplySummary {
    pub status: Option<CleanApplyStatus>,
    pub removed_label: Option<String>,
    pub removed_bytes: Option<i64>,
    pub item_count: u32,
    pub summary: Option<String>,
}

/// Parse the apply report text (ANSI already stripped). The summary heading
/// (`Cleanup complete|cancelled|interrupted|incomplete`) gives the status;
/// the «Removed: <size> · N items» line gives the removed size and count;
/// the «Free space: …» line is kept as the summary. The last occurrence of
/// each wins — the final summary block is the authoritative one. A heading
/// the CLI never printed leaves [`ParsedApplySummary::status`] as `None` and
/// the caller falls back to its own cancel/timeout/exit knowledge. Nothing
/// panics on any shape.
pub fn parse_apply_summary(text: &str) -> ParsedApplySummary {
    let mut parsed = ParsedApplySummary::default();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(status) = apply_heading_status(trimmed) {
            parsed.status = Some(status);
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("Removed:") {
            parse_removed_line(rest, &mut parsed);
            continue;
        }
        if trimmed.starts_with("Free space:") {
            parsed.summary = Some(trimmed.to_owned());
        }
    }
    parsed
}

/// The status behind a summary heading line. The CLI prints the heading
/// between its `=====` dividers; a substring match keeps the parser robust
/// against the decorations around it.
fn apply_heading_status(trimmed: &str) -> Option<CleanApplyStatus> {
    if trimmed.contains("Cleanup complete") {
        Some(CleanApplyStatus::Complete)
    } else if trimmed.contains("Cleanup cancelled") {
        Some(CleanApplyStatus::Cancelled)
    } else if trimmed.contains("Cleanup interrupted") {
        Some(CleanApplyStatus::Interrupted)
    } else if trimmed.contains("Cleanup incomplete") {
        Some(CleanApplyStatus::Incomplete)
    } else {
        None
    }
}

/// One «Removed: …» summary line: the size before the « · » separator (a
/// `+` suffix or an unknown wording keeps the label without bytes), the
/// count after it («42 items», «1 item»).
fn parse_removed_line(rest: &str, parsed: &mut ParsedApplySummary) {
    let (size_part, count_part) = match rest.split_once('·') {
        Some((size, count)) => (size, Some(count)),
        None => (rest, None),
    };
    let label = size_part.trim();
    if !label.is_empty() {
        parsed.removed_label = Some(label.to_owned());
        parsed.removed_bytes = parse_size_label(label);
    }
    if let Some(count_part) = count_part {
        let digits: String = count_part
            .trim()
            .chars()
            .take_while(|character| character.is_ascii_digit())
            .collect();
        if let Ok(count) = digits.parse::<u32>() {
            parsed.item_count = count;
        }
    }
}

/// Whether the CLI reported the system section in this preview text:
/// «Admin access available, system preview included» says yes;
/// «System caches need sudo» — or silence — says no. The caller strips ANSI
/// first, exactly as for every other display text.
pub fn system_preview_included(text: &str) -> bool {
    text.lines().any(|line| {
        line.trim()
            .contains("Admin access available, system preview included")
    })
}

// ---------------------------------------------------------------------------
// Parsing the fresh list
// ---------------------------------------------------------------------------

/// The outcome of parsing a fresh `clean-list.txt`.
#[derive(Debug, Default)]
pub struct ParsedCleanList {
    pub categories: Vec<CleanCategory>,
    pub total_bytes: i64,
    pub item_count: u32,
    pub summary: Option<String>,
}

/// Parse the target-list export. `=== Category ===` lines open a category;
/// item lines are `path  # size` split at the **last** `" # "` occurrence (a
/// path may contain spaces and even `" # "` itself). Comments, blank lines and
/// items outside any category are skipped; relative and empty paths are
/// dropped; paths are standardized and deduplicated keeping the first
/// occurrence; categories without items are not published. Sizes behind a
/// known CLI mnemonic become bytes, anything else stays a label with no bytes.
pub fn parse_clean_list(text: &str) -> ParsedCleanList {
    let mut parsed = ParsedCleanList::default();
    let mut current: Option<CleanCategory> = None;
    let mut seen: HashSet<String> = HashSet::new();

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with('#') {
            if parsed.summary.is_none() && trimmed.starts_with("# Potential cleanup:") {
                parsed.summary = Some(trimmed.to_owned());
            }
            continue;
        }
        if trimmed.starts_with("===") {
            // Close the previous category (keeping only non-empty ones) and
            // open the next. A malformed header closes without opening.
            if let Some(category) = current.take() {
                if !category.items.is_empty() {
                    parsed.categories.push(category);
                }
            }
            current = category_name(trimmed).map(|name| CleanCategory {
                name,
                items: Vec::new(),
            });
            continue;
        }

        // An item line outside any category carries no group to show.
        let Some(category) = current.as_mut() else {
            continue;
        };

        // The separator is the last " # " of the raw line; the path may hold
        // spaces and even further " # " sequences.
        let (path_part, size_part) = match line.rfind(" # ") {
            Some(split) => (&line[..split], &line[split + 3..]),
            None => (line, ""),
        };
        let Some(path) = standardize_absolute_path(path_part) else {
            continue;
        };
        if !seen.insert(path.clone()) {
            continue;
        }
        let size_label = size_part.trim().to_owned();
        let size_bytes = parse_size_label(&size_label);
        category.items.push(CleanItem {
            path,
            size_bytes,
            size_label,
        });
        parsed.total_bytes = parsed.total_bytes.saturating_add(size_bytes.unwrap_or(0));
        parsed.item_count = parsed.item_count.saturating_add(1);
    }

    if let Some(category) = current.take() {
        if !category.items.is_empty() {
            parsed.categories.push(category);
        }
    }
    parsed
}

/// The name between the `===` markers of a category header, or `None` when the
/// header is malformed or empty.
fn category_name(trimmed: &str) -> Option<String> {
    let inner = trimmed
        .strip_prefix("===")?
        .strip_suffix("===")?
        .trim();
    if inner.is_empty() {
        None
    } else {
        Some(inner.to_owned())
    }
}

/// The absolute standardized path of an item line, or `None` for empty and
/// relative inputs. Standardization is lexical: separators collapse, `.` drops
/// and `..` resolves, so the result is always a clean absolute path.
pub fn standardize_absolute_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || !trimmed.starts_with('/') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    for component in trimmed.split('/') {
        match component {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            component => parts.push(component),
        }
    }
    let mut standardized = String::from("/");
    standardized.push_str(&parts.join("/"));
    Some(standardized)
}

/// The bytes behind a Mole size mnemonic: `0B`, `127KB`, `784.7MB`, `1.08GB`,
/// `1TB` — decimal units, case-insensitive, exactly the values the CLI's own
/// formatting round-trips to. An unknown mnemonic (`1 dir`, empty, a bare
/// unit) is `None`; so is a value that does not fit an `i64`. Nothing panics:
/// the arithmetic is `i128` with checked steps and a final `try_into`.
pub fn parse_size_label(label: &str) -> Option<i64> {
    let label = label.trim();
    // The unit starts at the first letter; everything before it must be a
    // plain decimal number.
    let split = label.find(|c: char| c.is_ascii_alphabetic())?;
    if split == 0 {
        return None;
    }
    let number = label[..split].trim();
    let unit = label[split..].trim();

    let multiplier: i128 = match unit.to_ascii_uppercase().as_str() {
        "B" => 1,
        "KB" => 1_000,
        "MB" => 1_000_000,
        "GB" => 1_000_000_000,
        "TB" => 1_000_000_000_000,
        _ => return None,
    };

    let mut parts = number.split('.');
    let integer = parts.next()?.trim();
    if integer.is_empty() || !integer.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let mut value: i128 = integer.parse().ok()?;
    if let Some(fraction) = parts.next() {
        if parts.next().is_some() {
            return None; // more than one decimal point
        }
        if fraction.is_empty() || !fraction.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        // Exact decimal arithmetic: the fraction contributes
        // digits * (multiplier / 10^digits), truncated below one byte.
        let fraction_value: i128 = fraction.parse().ok()?;
        let scale = multiplier / 10i128.pow(fraction.len() as u32);
        value = value
            .checked_mul(multiplier)?
            .checked_add(fraction_value.checked_mul(scale)?)?;
    } else {
        value = value.checked_mul(multiplier)?;
    }
    i64::try_from(value).ok()
}

// ---------------------------------------------------------------------------
// Whitelist management
// ---------------------------------------------------------------------------

/// The active patterns of a whitelist file: every trimmed, non-empty line that
/// is not a comment. Comments, blank lines and special tokens (`FINDER_METADATA`
/// and the like) are preserved in the file but are not patterns. An absent
/// file is an empty list, not an error.
#[uniffi::export]
pub fn read_whitelist(file: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };
    Ok(active_patterns(&text))
}

/// Append one pattern to the whitelist file, creating the parent directory.
/// Comments and every other line are preserved byte for byte; a pattern that
/// is already active is not duplicated. Empty and multi-line patterns are
/// rejected. Returns the active patterns after the change.
#[uniffi::export]
pub fn add_whitelist(file: String, pattern: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let pattern = validate_pattern(&pattern)?;

    let existing = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };
    if active_patterns(&existing).iter().any(|active| active == &pattern) {
        return Ok(active_patterns(&existing));
    }

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|error| MoleError::Storage {
            detail: format!("{}: {error}", parent.display()),
        })?;
    }
    // Keep the file line-structured: a previous line without its newline gets
    // one before the appended pattern. Nothing else is touched.
    let mut updated = existing;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(&pattern);
    updated.push('\n');
    write_whitelist_atomic(path, &updated)?;
    Ok(active_patterns(&updated))
}

/// Remove one pattern from the whitelist file: only the lines equal to it
/// (trimmed comparison) are dropped, every other line — comments, blank lines,
/// special tokens and other patterns — stays byte for byte. An absent file or
/// an absent pattern is not an error. Returns the active patterns after the
/// change.
#[uniffi::export]
pub fn remove_whitelist(file: String, pattern: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let pattern = validate_pattern(&pattern)?;

    let existing = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };

    let kept: Vec<&str> = existing
        .lines()
        .filter(|line| line.trim() != pattern)
        .collect();
    let updated = if kept.is_empty() {
        String::new()
    } else {
        let mut updated = kept.join("\n");
        updated.push('\n');
        updated
    };
    write_whitelist_atomic(path, &updated)?;
    Ok(active_patterns(&updated))
}

/// Writes the whitelist file atomically: a uniquely named temporary file in
/// the same directory is written first and renamed over the target, so a
/// reader never sees a half-written file. The temporary file is removed on
/// any failure. The rename replaces the target, so the existing file's
/// permissions are captured first and applied to the temporary file before
/// the rename.
fn write_whitelist_atomic(path: &Path, text: &str) -> Result<(), MoleError> {
    let parent = path.parent().unwrap_or(Path::new("."));
    let file_name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "whitelist".to_owned());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.subsec_nanos())
        .unwrap_or(0);
    let tmp = parent.join(format!(".{file_name}.tmp-{}-{nanos}", std::process::id()));
    let existing_permissions = fs::metadata(path).ok().map(|meta| meta.permissions());
    if let Err(error) = fs::write(&tmp, text.as_bytes()) {
        let _ = fs::remove_file(&tmp);
        return Err(MoleError::Storage {
            detail: format!("{}: {error}", tmp.display()),
        });
    }
    if let Some(permissions) = existing_permissions {
        if let Err(error) = fs::set_permissions(&tmp, permissions) {
            let _ = fs::remove_file(&tmp);
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", tmp.display()),
            });
        }
    }
    if let Err(error) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(MoleError::Storage {
            detail: format!("{}: {error}", path.display()),
        });
    }
    Ok(())
}

/// The trimmed active patterns of a whitelist file's text.
fn active_patterns(text: &str) -> Vec<String> {
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(str::to_owned)
        .collect()
}

/// A pattern must be a single, non-empty line.
fn validate_pattern(pattern: &str) -> Result<String, MoleError> {
    let trimmed = pattern.trim();
    if trimmed.is_empty() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist pattern must not be empty".to_owned(),
        });
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist pattern must be a single line".to_owned(),
        });
    }
    Ok(trimmed.to_owned())
}

/// Validate one whitelist pattern for the GUI editor (PLAN.md 06.1) and
/// return it in its canonical short form: an absolute path inside the home
/// becomes `~/…`, a `~`-pattern keeps its `~` shape (redundant separators
/// and trailing slashes collapse). Accepted shapes: an absolute path, a
/// `~/…` path, either carrying `*` globs. Rejected: empty and multi-line
/// values, `..` components, `/` and the home directory itself (a cleanup of
/// them would be pointless) and anything relative — Mole matches whitelist
/// patterns against absolute paths, so a relative value protects nothing.
/// The existing [`add_whitelist`] keeps its own, looser validation; this is
/// the stricter gate of the editor's «Обзор…»/field flow.
#[uniffi::export]
pub fn validate_whitelist_pattern(pattern: String, home: String) -> Result<String, MoleError> {
    let invalid = |detail: &str| MoleError::InvalidPath {
        detail: detail.to_owned(),
    };
    let home = standardize_absolute_path(&home).filter(|home| home != "/").ok_or_else(|| {
        invalid("the whitelist home must be an absolute path")
    })?;

    let trimmed = pattern.trim();
    if trimmed.is_empty() {
        return Err(invalid("the whitelist pattern must not be empty"));
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Err(invalid("the whitelist pattern must be a single line"));
    }
    // A `..` component walks above the pattern's own root: never a target.
    if trimmed.split('/').any(|component| component == "..") {
        return Err(invalid("the whitelist pattern must not contain \"..\""));
    }

    if trimmed.starts_with("~/") || trimmed == "~" {
        let inner = trimmed.strip_prefix("~/").unwrap_or("");
        return normalize_tilde_path(inner)
            .ok_or_else(|| invalid("the home directory itself would make the cleanup pointless"));
    }

    if trimmed.starts_with('/') {
        let standardized = standardize_absolute_path(trimmed)
            .expect("a trimmed path starting with '/' is absolute");
        if standardized == "/" {
            return Err(invalid("the whole filesystem would make the cleanup pointless"));
        }
        if standardized == home {
            return Err(invalid("the home directory itself would make the cleanup pointless"));
        }
        if let Some(relative) = standardized.strip_prefix(&format!("{home}/")) {
            return Ok(format!("~/{}", relative));
        }
        return Ok(standardized);
    }

    Err(invalid(
        "the whitelist pattern must be an absolute path, start with ~/, or be a glob of one",
    ))
}

/// The `~/…` form of a pattern's remainder after the `~/` prefix: collapsed
/// lexically like [`standardize_absolute_path`], or `None` when it denotes
/// the home itself (empty or `/` after collapsing).
fn normalize_tilde_path(inner: &str) -> Option<String> {
    let mut parts: Vec<&str> = Vec::new();
    for component in inner.split('/') {
        match component {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            component => parts.push(component),
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(format!("~/{}", parts.join("/")))
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::{os::unix::fs::PermissionsExt, path::PathBuf};

    fn fixture(name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../docs/cli-fixtures/1.77.0")
            .join(name)
    }

    /// A uniquely named scratch home for the process-launching tests.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-clean-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn write_script(dir: &Path, name: &str, body: &str) -> String {
        let path = dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write script");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod script");
        path.to_string_lossy().into_owned()
    }

    /// The packaged fixture parses into its three categories with the exact
    /// paths, sizes and summary line the CLI produced.
    #[test]
    fn parses_fresh_list_fixture() {
        let text = fs::read_to_string(fixture("clean-list.txt")).expect("fixture readable");
        let parsed = parse_clean_list(&text);

        assert_eq!(parsed.categories.len(), 3);
        let essentials = &parsed.categories[0];
        assert_eq!(essentials.name, "User essentials");
        assert_eq!(essentials.items.len(), 1);
        assert_eq!(essentials.items[0].path, "/Users/example/.Trash/fixture.txt");
        assert_eq!(essentials.items[0].size_bytes, Some(4_000));
        assert_eq!(essentials.items[0].size_label, "4KB");

        let browsers = &parsed.categories[1];
        assert_eq!(browsers.name, "Browsers");
        assert_eq!(
            browsers.items[0].path,
            "/Applications/Example Browser.app/Contents/Frameworks/Versions/1",
            "a path with spaces survives the last-\" # \" split"
        );
        assert_eq!(browsers.items[0].size_bytes, Some(784_700_000));

        let developer = &parsed.categories[2];
        assert_eq!(developer.name, "Developer tools");
        assert_eq!(developer.items[0].path, "/var/folders/xx/example/C/clang/ModuleCache");
        assert_eq!(developer.items[0].size_bytes, Some(294_700_000));

        assert_eq!(parsed.item_count, 3);
        assert_eq!(parsed.total_bytes, 4_000 + 784_700_000 + 294_700_000);
        assert_eq!(parsed.summary.as_deref(), Some("# Potential cleanup: 1.08GB"));
    }

    /// Paths with spaces, duplicate entries, relative paths, items outside a
    /// category and comment lines all behave as specified.
    #[test]
    fn parses_paths_spaces_duplicates_and_strays() {
        let text = "\
=== My Category ===
/Users/x/My Cache.app  # 4KB
/Users/x/My Cache.app  # 4KB
relative/path/file  # 1KB
/Users/x/Trail   # 1KB
/Users/x/Inside # Hash  # 2KB

# A comment inside the category
=== Empty Category ===
=== Second ===
/Users/x/second  # 0B
";
        let parsed = parse_clean_list(text);
        assert_eq!(parsed.categories.len(), 2, "the empty category is not published");

        let first = &parsed.categories[0];
        assert_eq!(first.name, "My Category");
        assert_eq!(first.items.len(), 3,
                   "the duplicate and the relative path are dropped; the rest kept once");
        assert_eq!(first.items[0].path, "/Users/x/My Cache.app");
        assert_eq!(first.items[0].size_bytes, Some(4_000));
        assert_eq!(first.items[1].path, "/Users/x/Trail", "trailing spaces are standardized away");
        assert_eq!(first.items[1].size_bytes, Some(1_000));
        // "/Users/x/Inside # Hash  # 2KB" splits at the LAST " # ": the path
        // keeps its inner " # " and the size is the trailing mnemonic.
        assert_eq!(first.items[2].path, "/Users/x/Inside # Hash");
        assert_eq!(first.items[2].size_bytes, Some(2_000));

        let second = &parsed.categories[1];
        assert_eq!(second.name, "Second");
        assert_eq!(second.items[0].path, "/Users/x/second");
        assert_eq!(second.items[0].size_bytes, Some(0));

        assert_eq!(parsed.item_count, 4, "relative and duplicate lines do not count");
        assert_eq!(parsed.total_bytes, 4_000 + 1_000 + 2_000 + 0);
    }

    /// Cyrillic paths with spaces and both Unicode forms of one name survive
    /// the list parser unchanged. NFC «Ёлка» (U+0401) and NFD «Е» + combining
    /// diaeresis + «лка» are different byte strings and the parser does not
    /// normalize: both lines stay as separate items (a documented limitation —
    /// the interface shows what the CLI listed), while an exact duplicate is
    /// still dropped once.
    #[test]
    fn parses_cyrillic_spaces_and_nfc_nfd_forms() {
        let spaced = "/Users/x/My Cache/Файл 1.txt";
        let nfc = "/Users/x/Кэш Ёлка";
        let nfd = "/Users/x/Кэш \u{0415}\u{0308}лка";
        let text = format!(
            "=== Пользователь ===\n{spaced}  # 4KB\n{nfc}  # 1KB\n{nfd}  # 2KB\n{nfc}  # 1KB\n"
        );
        let parsed = parse_clean_list(&text);
        assert_eq!(parsed.categories.len(), 1, "the Cyrillic category name survives");
        let items = &parsed.categories[0].items;
        assert_eq!(items.len(), 3, "the exact NFC duplicate is dropped once");
        assert_eq!(items[0].path, spaced);
        assert_eq!(items[0].size_bytes, Some(4_000));
        assert_eq!(items[1].path, nfc, "the Cyrillic path with spaces survives");
        assert_eq!(items[1].size_bytes, Some(1_000));
        assert_eq!(items[2].path, nfd,
                   "NFD is not normalized to NFC: both forms are kept");
        assert_eq!(items[2].size_bytes, Some(2_000));
        assert_eq!(parsed.item_count, 3);
        assert_eq!(parsed.total_bytes, 7_000);
    }

    /// An item line without any separator keeps an empty label and no bytes;
    /// an empty size field behaves the same.
    #[test]
    fn unknown_size_shapes_keep_their_label() {
        let parsed = parse_clean_list("=== C ===\n/Users/x/a  # 1 dir\n/Users/x/b  # \n/Users/x/c\n");
        assert_eq!(parsed.categories.len(), 1);
        let items = &parsed.categories[0].items;
        assert_eq!(items.len(), 3);
        assert_eq!(items[0].size_label, "1 dir");
        assert_eq!(items[0].size_bytes, None);
        assert_eq!(items[1].size_label, "");
        assert_eq!(items[1].size_bytes, None);
        assert_eq!(items[2].size_label, "");
        assert_eq!(items[2].size_bytes, None);
        assert_eq!(parsed.item_count, 3);
        assert_eq!(parsed.total_bytes, 0);
    }

    /// The size mnemonics round-trip the CLI's own decimal formatting, and
    /// nothing panics on unknown shapes or overflow.
    #[test]
    fn parses_size_mnemonics_without_panicking() {
        assert_eq!(parse_size_label("0B"), Some(0));
        assert_eq!(parse_size_label("127KB"), Some(127_000));
        assert_eq!(parse_size_label("784.7MB"), Some(784_700_000));
        assert_eq!(parse_size_label("1.08GB"), Some(1_080_000_000));
        assert_eq!(parse_size_label("1TB"), Some(1_000_000_000_000));
        assert_eq!(parse_size_label("1.00GB"), Some(1_000_000_000));
        assert_eq!(parse_size_label("0.5MB"), Some(500_000));
        assert_eq!(parse_size_label("1tb"), Some(1_000_000_000_000), "case-insensitive");
        assert_eq!(parse_size_label(" 4kb "), Some(4_000), "surrounding space");

        // Unknown shapes carry no bytes.
        assert_eq!(parse_size_label("1 dir"), None);
        assert_eq!(parse_size_label(""), None);
        assert_eq!(parse_size_label("KB"), None);
        assert_eq!(parse_size_label("1.2.3GB"), None);
        assert_eq!(parse_size_label(".5MB"), None);
        assert_eq!(parse_size_label("12x"), None);

        // A sign is not a size: the number must be plain decimal digits
        // (regression pinned from the review — the parser already rejects
        // both, this keeps it that way).
        assert_eq!(parse_size_label("-4KB"), None);
        assert_eq!(parse_size_label("+4KB"), None);

        // Overflow does not panic: the value simply does not fit an i64.
        assert_eq!(parse_size_label("9999999999TB"), None);
        assert_eq!(parse_size_label("99999999999999999999999999B"), None);
    }

    /// Standardization is lexical and always yields a clean absolute path.
    #[test]
    fn standardizes_absolute_paths() {
        assert_eq!(standardize_absolute_path("/Users/x//My  Cache/"), Some("/Users/x/My  Cache".into()));
        assert_eq!(standardize_absolute_path("/a/./b"), Some("/a/b".into()));
        assert_eq!(standardize_absolute_path("/a/b/../c"), Some("/a/c".into()));
        assert_eq!(standardize_absolute_path("/.."), Some("/".into()));
        assert_eq!(standardize_absolute_path("relative/x"), None);
        assert_eq!(standardize_absolute_path(""), None);
        assert_eq!(standardize_absolute_path("   "), None);
    }

    /// End to end through the scanner: the child receives `clean --dry-run`
    /// as argv with the given HOME, a list this run produced is parsed, and
    /// the whitelist file is reported.
    #[tokio::test]
    async fn scanner_passes_argv_home_and_parses_a_fresh_list() {
        let dir = scratch("argv");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let home_file = dir.join("home-env").to_string_lossy().into_owned();
        let home_str = home.to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &r#"[ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
printf '%s %s' "$1" "$2" > "{argv}"
printf '%s' "$HOME" > "{homef}"
mkdir -p "$HOME/.config/mole"
cat > "$HOME/.config/mole/clean-list.txt" <<'LIST'
=== Caches ===
{home}/Library/Caches/example  # 127KB
LIST
printf 'FINDER_METADATA\n%s/Library/Caches/example\n' "$HOME" > "$HOME/.config/mole/whitelist"
printf 'Clean Your Mac\nPotential space: 127KB\n'
"#
            .replace("{argv}", &argv_file)
            .replace("{homef}", &home_file)
            .replace("{home}", &home_str),
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert_eq!(fs::read_to_string(&argv_file).expect("argv"), "clean --dry-run");
        assert_eq!(
            fs::read_to_string(&home_file).expect("home env"),
            home.to_string_lossy(),
            "the child HOME is the explicit parameter"
        );
        assert!(result.list_fresh, "the script produced the list during this run");
        assert_eq!(result.item_count, 1);
        assert_eq!(result.categories[0].name, "Caches");
        assert_eq!(result.categories[0].items[0].path,
                   format!("{}/Library/Caches/example", home.to_string_lossy()));
        assert_eq!(result.categories[0].items[0].size_bytes, Some(127_000));
        assert_eq!(result.total_bytes, 127_000);
        assert_eq!(result.whitelist,
                   vec!["FINDER_METADATA".to_owned(),
                        format!("{}/Library/Caches/example", home.to_string_lossy())]);
        assert!(result.stdout_text.contains("Clean Your Mac"));
        assert!(!result.stdout_text.contains("#)"), "the stray printf artifact is not there");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list that existed before and was not rewritten by this run is stale:
    /// no categories, but the stdout text still arrives.
    #[tokio::test]
    async fn stale_list_is_not_parsed() {
        let dir = scratch("stale");
        let home = dir.join("home");
        let mole = home.join(".config/mole");
        fs::create_dir_all(&mole).expect("mole dir");
        let list = mole.join("clean-list.txt");
        fs::write(&list, "=== Old ===\n/old/path  # 1GB\n").expect("old list");
        let script = write_script(&dir, "quiet-mo", "printf 'Dry run complete\\n'");

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh, "an untouched list is stale");
        assert!(result.categories.is_empty(), "a stale list is never parsed");
        assert_eq!(result.item_count, 0);
        assert_eq!(result.total_bytes, 0);
        assert_eq!(result.stdout_text, "Dry run complete\n");
        assert!(result.preview_token.is_empty(),
                "a stale scan issues no token: the apply stays closed");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stale scan issues no token and clears the previous one, so the apply
    /// stays closed even with the token of an earlier fresh scan: the list
    /// the user would confirm is not the list the apply would run (the apply
    /// rescans from scratch).
    #[tokio::test]
    async fn stale_scan_issues_no_token_and_closes_the_apply() {
        let dir = scratch("stale-scan-token");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let marker = dir.join("marker");
        // The dry run writes the list on its first call only: the first scan
        // is fresh, the second finds the list untouched (stale).
        let script = write_script(
            &dir,
            "once-mo",
            &format!(
                r#"if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
    if [ ! -f "$HOME/.listed" ]; then
        touch "$HOME/.listed"
        mkdir -p "$HOME/.config/mole"
        printf '=== Caches ===\n%s/Library/Caches/example  # 4KB\n' "$HOME" > "$HOME/.config/mole/clean-list.txt"
    fi
    printf 'ok\n'
else
    printf invoked > "{marker}"
    printf '=====\nCleanup complete\n=====\n'
fi"#,
                marker = marker.to_string_lossy(),
            ),
        );
        let home_str = home.to_string_lossy().into_owned();

        let _guard = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        unsafe { std::env::remove_var("MOLE_GUI_CLEAN_APPLY") };

        let scanner = CleanScanner::new();
        let fresh = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("the first scan produces the list");
        assert!(fresh.list_fresh);
        assert!(!fresh.preview_token.is_empty(), "the fresh scan issues a token");

        let stale = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("the second scan runs");
        assert!(!stale.list_fresh, "the list was not rewritten: stale");
        assert!(stale.preview_token.is_empty(), "a stale scan issues no token");

        // The stale (empty) token and the earlier fresh one are both stale:
        // the stale scan cleared the scanner's slot.
        for token in [stale.preview_token.clone(), fresh.preview_token.clone()] {
            match scanner
                .apply(script.clone(), home_str.clone(), false, token)
                .await
            {
                Err(MoleError::StalePreview) => {}
                other => panic!("expected StalePreview, got {other:?}"),
            }
        }
        assert!(!marker.exists(), "the refused token never spawns");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list this run rewrote is fresh even when it existed before.
    #[tokio::test]
    async fn rewritten_list_is_fresh() {
        let dir = scratch("rewritten");
        let home = dir.join("home");
        let mole = home.join(".config/mole");
        fs::create_dir_all(&mole).expect("mole dir");
        let list = mole.join("clean-list.txt");
        fs::write(&list, "=== Old ===\n/old/path  # 1GB\n").expect("old list");
        let script = write_script(
            &dir,
            "rewrite-mo",
            r#"sleep 0.02
printf '=== New ===\n%s/fresh  # 2MB\n' "$HOME" > "$HOME/.config/mole/clean-list.txt"
printf 'ok\n'"#,
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(result.list_fresh);
        assert_eq!(result.categories.len(), 1);
        assert_eq!(result.categories[0].name, "New");
        assert_eq!(result.categories[0].items[0].size_bytes, Some(2_000_000));
        let _ = fs::remove_dir_all(&dir);
    }

    /// An absent list stays absent: not fresh, no categories, stdout kept.
    #[tokio::test]
    async fn missing_list_is_not_fresh() {
        let dir = scratch("missing");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(&dir, "no-list-mo", "printf 'nothing to clean\\n'");

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh);
        assert!(result.categories.is_empty());
        assert_eq!(result.stdout_text, "nothing to clean\n");
        assert!(result.whitelist.is_empty(), "an absent whitelist file is empty");
        assert!(result.preview_token.is_empty(), "a stale scan issues no token");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list this run "produced" but that cannot be read — a directory sits
    /// at the `clean-list.txt` path — is reported stale, not falsely fresh
    /// and empty.
    #[tokio::test]
    async fn unreadable_fresh_list_is_stale() {
        let dir = scratch("unreadable");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(
            &dir,
            "dir-list-mo",
            r#"mkdir -p "$HOME/.config/mole"
mkdir "$HOME/.config/mole/clean-list.txt"
printf 'ok\n'"#,
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh, "a directory at the list path reads as stale");
        assert!(result.categories.is_empty());
        assert_eq!(result.item_count, 0);
        assert_eq!(result.total_bytes, 0);
        assert!(result.summary.is_none());
        assert!(result.stdout_text.contains("ok"), "stdout is kept either way");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A non-zero exit becomes `Failed` with the stderr detail, or the stdout
    /// text when stderr carries nothing; ANSI is stripped from both.
    #[tokio::test]
    async fn non_zero_exit_reports_failed() {
        let dir = scratch("exit");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let home_str = home.to_string_lossy().into_owned();

        let stderr_script = write_script(
            &dir,
            "fail-mo",
            r#"printf '\033[31mclean failed badly\033[0m\n' >&2
exit 3"#,
        );
        match CleanScanner::new().scan(stderr_script.clone(), home_str.clone()).await {
            Err(MoleError::Failed { status, detail }) => {
                assert!(status.contains('3'), "the exit status is kept: {status}");
                assert_eq!(detail, "clean failed badly", "ANSI-free stderr detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }

        let stdout_script = write_script(
            &dir,
            "quiet-fail-mo",
            r#"printf 'warning: could not read X\n'
exit 1"#,
        );
        match CleanScanner::new().scan(stdout_script, home_str).await {
            Err(MoleError::Failed { detail, .. }) => {
                assert_eq!(detail, "warning: could not read X", "stdout feeds the detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Cancelling kills the child: the scan returns `Cancelled` and the
    /// process Mole would have spawned is gone.
    #[tokio::test]
    async fn cancel_kills_the_child() {
        let dir = scratch("cancel");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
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

        let scanner = CleanScanner::new();
        let task_scanner = scanner.clone();
        let task = tokio::spawn(async move {
            task_scanner
                .scan(script, home.to_string_lossy().into_owned())
                .await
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
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "the child must run before cancel");

        scanner.cancel();
        assert!(matches!(task.await.expect("join"), Err(MoleError::Cancelled)));

        for _ in 0..50 {
            if unsafe { libc::kill(pid, 0) } == -1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "the child must be dead");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Path validation happens before anything launches.
    #[tokio::test]
    async fn scan_validates_paths() {
        let scanner = CleanScanner::new();
        assert!(matches!(
            scanner.scan("relative/mo".to_owned(), "/home".to_owned()).await,
            Err(MoleError::RelativePath)
        ));
        assert!(matches!(
            scanner.scan("/bin/mo".to_owned(), "relative/home".to_owned()).await,
            Err(MoleError::InvalidPath { .. })
        ));
        assert!(matches!(
            scanner.scan("/bin/mo".to_owned(), String::new()).await,
            Err(MoleError::InvalidPath { .. })
        ));
    }

    /// A missing absolute executable is a typed `NotFound` from the launch
    /// site: the spawn fails before any argument matters, and the scan neither
    /// panics nor hangs.
    #[tokio::test]
    async fn missing_executable_is_not_found() {
        let dir = scratch("missing-exec");
        let missing = dir.join("no-such-mo").to_string_lossy().into_owned();
        match CleanScanner::new()
            .scan(missing, dir.to_string_lossy().into_owned())
            .await
        {
            Err(MoleError::NotFound) => {}
            other => panic!("expected NotFound, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Whitelist read/add/remove preserve comments, blank lines and special
    /// tokens, reject bad patterns, never duplicate and only drop the exact
    /// requested line.
    #[test]
    fn whitelist_roundtrip() {
        let dir = scratch("whitelist");
        let file = dir.join(".config/mole/whitelist");
        let file_str = file.to_string_lossy().into_owned();

        // An absent file is an empty list, and adding creates the parents.
        assert_eq!(read_whitelist(file_str.clone()).expect("read"), Vec::<String>::new());
        let updated = add_whitelist(file_str.clone(), "/Users/x/Library/Caches/example".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/Library/Caches/example".to_owned()]);
        assert!(file.exists(), "the parent directories were created");

        // Comments, blank lines and special tokens survive; a duplicate is not
        // added; a multi-line or empty pattern is rejected.
        fs::write(
            &file,
            "# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n/Users/x/Library/Caches/example\n",
        )
        .expect("seed whitelist");
        assert_eq!(
            read_whitelist(file_str.clone()).expect("read"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]
        );
        assert_eq!(
            add_whitelist(file_str.clone(), "/Users/x/Library/Caches/example".to_owned()).expect("dup add"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()],
            "an already-active pattern is not duplicated"
        );
        assert!(matches!(add_whitelist(file_str.clone(), "  ".to_owned()),
                         Err(MoleError::InvalidPath { .. })));
        assert!(matches!(add_whitelist(file_str.clone(), "a\nb".to_owned()),
                         Err(MoleError::InvalidPath { .. })));

        // Adding a second pattern keeps everything else byte for byte.
        let updated = add_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("add");
        assert_eq!(updated.len(), 3);
        let text = fs::read_to_string(&file).expect("text");
        assert!(text.contains("# Mole Whitelist"));
        assert!(text.contains("FINDER_METADATA"));
        assert!(text.contains("~/Library/Logs/old"));

        // Removal drops only the exact line.
        let updated = remove_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("remove");
        assert_eq!(updated, vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]);
        let text = fs::read_to_string(&file).expect("text");
        assert!(text.contains("# keep me"));
        assert!(text.contains("FINDER_METADATA"));
        assert!(!text.contains("old"));

        // Removing an absent pattern or from an absent file is not an error.
        assert_eq!(
            remove_whitelist(file_str.clone(), "/not/there".to_owned()).expect("remove absent"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// A whitelist line without its trailing newline gets one before an
    /// append, so the file stays line-structured.
    #[test]
    fn whitelist_append_fixes_a_missing_final_newline() {
        let dir = scratch("whitelist-nonl");
        let file = dir.join("whitelist");
        fs::write(&file, "# header\n/Users/x/keep").expect("seed");
        let updated = add_whitelist(file.to_string_lossy().into_owned(), "/Users/x/new".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/keep".to_owned(), "/Users/x/new".to_owned()]);
        assert_eq!(fs::read_to_string(&file).expect("text"), "# header\n/Users/x/keep\n/Users/x/new\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Several additions and removals through the atomic writer keep the file
    /// intact: comments and special tokens stay in place, the patterns are
    /// exact, and no temporary file is left behind. (Atomicity itself needs
    /// an injected failure to observe; this pins the write path's result.)
    #[test]
    fn whitelist_atomic_roundtrip_keeps_the_file_intact() {
        let dir = scratch("whitelist-atomic");
        let file = dir.join(".config/mole/whitelist");
        let file_str = file.to_string_lossy().into_owned();
        fs::create_dir_all(file.parent().expect("parent")).expect("parents");
        fs::write(
            &file,
            "# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n",
        )
        .expect("seed");

        for pattern in [
            "/Users/x/Library/Caches/example",
            "~/Library/Logs/old",
            "/Users/x/Library/Mobile Documents*",
        ] {
            add_whitelist(file_str.clone(), pattern.to_owned()).expect("add");
        }
        remove_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("remove");
        add_whitelist(file_str.clone(), "/Users/x/new".to_owned()).expect("add after remove");

        let text = fs::read_to_string(&file).expect("read");
        assert_eq!(
            read_whitelist(file_str.clone()).expect("read patterns"),
            vec![
                "FINDER_METADATA".to_owned(),
                "/Users/x/Library/Caches/example".to_owned(),
                "/Users/x/Library/Mobile Documents*".to_owned(),
                "/Users/x/new".to_owned(),
            ]
        );
        assert!(text.starts_with("# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n"),
            "the comments and the token kept their place: {text:?}");
        assert!(!text.contains("Logs/old"), "the removed pattern is gone");
        assert!(!text.contains(".tmp"), "no temporary file leaked into the text");
        let leftovers: Vec<String> = fs::read_dir(file.parent().expect("parent"))
            .expect("dir")
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "the atomic writer cleans up: {leftovers:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    /// The atomic writer preserves the target file's permissions: the rename
    /// replaces the file, so the permissions are captured first and applied
    /// to the temporary file before the rename.
    #[test]
    fn whitelist_atomic_write_preserves_permissions() {
        let dir = scratch("whitelist-perms");
        let file = dir.join("whitelist");
        fs::write(&file, "# header\n").expect("seed");
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).expect("mode 0600");

        let updated = add_whitelist(file.to_string_lossy().into_owned(), "/Users/x/keep".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/keep".to_owned()]);
        let meta = fs::metadata(&file).expect("metadata");
        assert_eq!(meta.permissions().mode() & 0o777, 0o600,
            "the permissions survive the atomic write");
        let text = fs::read_to_string(&file).expect("text");
        assert_eq!(text, "# header\n/Users/x/keep\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Relative whitelist paths are rejected before any IO.
    #[test]
    fn whitelist_validates_paths() {
        assert!(matches!(read_whitelist("relative".to_owned()), Err(MoleError::InvalidPath { .. })));
        assert!(matches!(add_whitelist("rel".to_owned(), "x".to_owned()), Err(MoleError::InvalidPath { .. })));
        assert!(matches!(remove_whitelist("rel".to_owned(), "x".to_owned()), Err(MoleError::InvalidPath { .. })));
    }

    // -----------------------------------------------------------------------
    // The apply report parser
    // -----------------------------------------------------------------------

    /// The packaged apply summary fixture parses into its heading status,
    /// the removed size/count and the free-space line. (The fixture is
    /// synthesized from the 1.77.0 script source: the real apply was never
    /// run — PLAN.md 06.1 gates it.)
    #[test]
    fn parses_the_apply_summary_fixture() {
        let text = fs::read_to_string(fixture("clean-apply-summary.txt")).expect("fixture readable");
        let parsed = parse_apply_summary(&text);
        assert_eq!(parsed.status, Some(CleanApplyStatus::Complete));
        assert_eq!(parsed.removed_label.as_deref(), Some("1.2GB"));
        assert_eq!(parsed.removed_bytes, Some(1_200_000_000));
        assert_eq!(parsed.item_count, 42);
        assert_eq!(parsed.summary.as_deref(), Some("Free space: 234.12GB (+1.2GB)"));
    }

    /// Every summary heading maps to its status, an ANSI-painted heading
    /// parses after the strip, and the last occurrence wins.
    #[test]
    fn apply_heading_shapes() {
        let status_of = |text: &str| parse_apply_summary(text).status;
        assert_eq!(status_of("=====\nCleanup complete\n====="), Some(CleanApplyStatus::Complete));
        assert_eq!(status_of("Cleanup cancelled"), Some(CleanApplyStatus::Cancelled));
        assert_eq!(status_of("Cleanup interrupted"), Some(CleanApplyStatus::Interrupted));
        assert_eq!(status_of("Cleanup incomplete"), Some(CleanApplyStatus::Incomplete));
        // Painted by the CLI's own color variables.
        let painted = "\u{1b}[34mCleanup complete\u{1b}[0m\n";
        assert_eq!(status_of(&crate::strip_ansi(painted)), Some(CleanApplyStatus::Complete));
        // A dry-run heading is not an apply status.
        assert_eq!(status_of("Dry run complete - no changes made"), None);
        // The final summary block is authoritative.
        assert_eq!(
            status_of("Cleanup incomplete\nNoise\nCleanup complete\n"),
            Some(CleanApplyStatus::Complete)
        );
    }

    /// The «Removed: …» line shapes: a plain size, a singular count, a `+`
    /// suffix and an unknown wording keep the label without bytes; garbage
    /// and empty output carry nothing and never panic.
    #[test]
    fn apply_removed_line_shapes() {
        let plain = parse_apply_summary("Removed: 4KB · 3 items\n");
        assert_eq!(plain.removed_label.as_deref(), Some("4KB"));
        assert_eq!(plain.removed_bytes, Some(4_000));
        assert_eq!(plain.item_count, 3);

        let singular = parse_apply_summary("Removed: 127KB · 1 item\n");
        assert_eq!(singular.item_count, 1);

        let no_count = parse_apply_summary("Removed: 1.08GB\n");
        assert_eq!(no_count.removed_label.as_deref(), Some("1.08GB"));
        assert_eq!(no_count.removed_bytes, Some(1_080_000_000));
        assert_eq!(no_count.item_count, 0);

        let partial = parse_apply_summary("Removed: 1.2GB+\n");
        assert_eq!(partial.removed_label.as_deref(), Some("1.2GB+"));
        assert_eq!(partial.removed_bytes, None, "a partially measured total keeps no bytes");

        let measured = parse_apply_summary("Removed: Partially measured · 2 items\n");
        assert_eq!(measured.removed_label.as_deref(), Some("Partially measured"));
        assert_eq!(measured.removed_bytes, None);
        assert_eq!(measured.item_count, 2);

        let garbage = parse_apply_summary("random words\n\n\n");
        assert_eq!(garbage.status, None);
        assert!(garbage.removed_label.is_none());
        assert!(garbage.removed_bytes.is_none());
        assert_eq!(garbage.item_count, 0);
        assert!(garbage.summary.is_none());

        let empty = parse_apply_summary("");
        assert_eq!(empty.status, None);
        assert!(empty.summary.is_none());
    }

    /// The apply report builder: the CLI heading is authoritative; without
    /// it the GUI's cancel/timeout knowledge and the exit code decide.
    #[test]
    fn apply_status_fallback_order() {
        let build = |cancelled: bool, timed_out: bool, exit_code: i32, text: &str| {
            apply_data_from_text(text, "", exit_code, false, cancelled, timed_out)
        };
        // The heading wins over every fallback.
        let data = build(true, true, 143, "Cleanup cancelled\n");
        assert_eq!(data.status, CleanApplyStatus::Cancelled);
        let data = build(false, false, 0, "Cleanup complete\nRemoved: 1.2GB · 42 items\n");
        assert_eq!(data.status, CleanApplyStatus::Complete);
        assert_eq!(data.item_count, 42);
        // No heading: cancel, then timeout, then a non-zero exit, then done.
        assert_eq!(build(true, false, 143, "").status, CleanApplyStatus::Cancelled);
        assert_eq!(build(false, true, 143, "").status, CleanApplyStatus::Interrupted);
        assert_eq!(build(false, false, 1, "noise\n").status, CleanApplyStatus::Failed);
        assert_eq!(build(false, false, 0, "").status, CleanApplyStatus::Complete);
    }

    /// The system-section classification: the CLI's «included» line says
    /// yes, «need sudo» (or silence) says no, painted text classifies after
    /// the strip.
    #[test]
    fn classifies_the_system_preview_lines() {
        assert!(system_preview_included(
            "✓ Admin access available, system preview included\n"
        ));
        assert!(!system_preview_included(
            "⚠ System caches need sudo, run sudo -v && mo clean --dry-run for full preview\n"
        ));
        assert!(!system_preview_included("Dry Run Mode, Preview only, no deletions\n"));
        assert!(!system_preview_included(""));
        let painted = "\u{1b}[32m✓ Admin access available, system preview included\u{1b}[0m\n";
        assert!(system_preview_included(&crate::strip_ansi(painted)));
    }

    // -----------------------------------------------------------------------
    // The apply gate
    // -----------------------------------------------------------------------

    /// The gate matrix: the feature is necessary, the env token is
    /// necessary, and the standard Homebrew paths need the second token. A
    /// non-Homebrew path (a stub, a custom install) needs only the token.
    #[test]
    fn apply_gate_matrix() {
        let env_with = |tokens: &[(&str, &str)]| {
            let owned: Vec<(String, String)> = tokens
                .iter()
                .map(|(key, value)| ((*key).to_owned(), (*value).to_owned()))
                .collect();
            move |key: &str| {
                owned
                    .iter()
                    .find(|(name, _)| name == key)
                    .map(|(_, value)| value.clone())
            }
        };
        let token = &[("MOLE_GUI_CLEAN_APPLY", "1")];
        let both = &[("MOLE_GUI_CLEAN_APPLY", "1"), ("MOLE_GUI_ALLOW_REAL_MOLE", "1")];
        let homebrew_arm = "/opt/homebrew/bin/mo";
        let homebrew_intel = "/usr/local/bin/mo";

        // Feature off: nothing passes, whatever the env carries.
        assert!(!apply_gate_allows_with(homebrew_arm, false, env_with(both)));
        assert!(!apply_gate_allows_with("/tmp/stub-mo", false, env_with(token)));
        // Feature on, no token: blocked.
        assert!(!apply_gate_allows_with(homebrew_arm, true, env_with(&[])));
        // Token, Homebrew path without the second token: blocked.
        assert!(!apply_gate_allows_with(homebrew_arm, true, env_with(token)));
        assert!(!apply_gate_allows_with(homebrew_intel, true, env_with(token)));
        // Token plus the second token: open, on both Homebrew paths.
        assert!(apply_gate_allows_with(homebrew_arm, true, env_with(both)));
        assert!(apply_gate_allows_with(homebrew_intel, true, env_with(both)));
        // A non-Homebrew path needs only the token.
        assert!(apply_gate_allows_with("/tmp/stub-mo", true, env_with(token)));
        // Empty and whitespace-only values do not count.
        assert!(!apply_gate_allows_with(
            homebrew_arm,
            true,
            env_with(&[("MOLE_GUI_CLEAN_APPLY", "  "), ("MOLE_GUI_ALLOW_REAL_MOLE", "1")])
        ));
        assert!(!apply_gate_allows_with(
            homebrew_arm,
            true,
            env_with(&[("MOLE_GUI_CLEAN_APPLY", "1"), ("MOLE_GUI_ALLOW_REAL_MOLE", "")])
        ));
    }

    /// Serializes the tests that read or write the process environment
    /// around `apply` (the gate reads it at its spawn point).
    static ENV_LOCK: Mutex<()> = Mutex::new(());

    /// A stub Mole that records its invocations: a dry run produces a fresh
    /// target list and prints a preview line, the apply prints a complete
    /// summary and touches the marker.
    fn apply_stub(dir: &Path, name: &str, marker: &Path) -> (String, PathBuf) {
        let argv_file = dir.join(format!("{name}-argv"));
        let marker_str = marker.to_string_lossy().into_owned();
        let argv_str = argv_file.to_string_lossy().into_owned();
        let script = write_script(
            dir,
            name,
            &format!(
                r#"if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
    mkdir -p "$HOME/.config/mole"
    printf '=== Caches ===\n%s/Library/Caches/example  # 4KB\n' "$HOME" > "$HOME/.config/mole/clean-list.txt"
    printf 'Dry Run Mode, Preview only, no deletions\n'
    printf 'System caches need sudo, run sudo -v && mo clean --dry-run for full preview\n'
else
    printf '%s\n' "$@" > "{argv}"
    printf '%s' invoked > "{marker}"
    printf '=====\nCleanup complete\nRemoved: 1.2GB · 42 items\nFree space: 234.12GB (+1.2GB)\n'
fi"#,
                argv = argv_str,
                marker = marker_str,
            ),
        );
        (script, argv_file)
    }

    /// The gate blocks the real apply end to end: without the feature (and
    /// the env token) `apply` returns `ApplyDisabled`, the stub Mole is never
    /// invoked — its marker file stays absent — and for the admin path no
    /// sudo dialog can appear, because nothing is spawned at all.
    #[tokio::test]
    async fn apply_gate_blocks_without_feature_and_token() {
        let dir = scratch("gate");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let marker = dir.join("marker");
        let (script, _argv_file) = apply_stub(&dir, "gate-mo", &marker);
        let home_str = home.to_string_lossy().into_owned();

        let _guard = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        unsafe { std::env::remove_var("MOLE_GUI_CLEAN_APPLY") };

        let scanner = CleanScanner::new();
        let preview = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("the preview runs");
        assert!(!preview.system_preview_included, "the stub reported «need sudo»");

        // Without the feature the fresh token alone unlocks nothing — for
        // both mechanisms, and the stub is never reached.
        for with_admin in [false, true] {
            match scanner
                .apply(script.clone(), home_str.clone(), with_admin, preview.preview_token.clone())
                .await
            {
                Err(MoleError::ApplyDisabled) => {}
                other => panic!("expected ApplyDisabled for with_admin={with_admin}, got {other:?}"),
            }
        }
        assert!(!marker.exists(), "the stub was never invoked");
        assert!(!clean_apply_available(), "the gate reports unavailable");
        // The blocked apply did not spend the token: the gate, not the
        // preview, is what stands in the way.
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stale or empty preview token is rejected before anything spawns:
    /// the marker stays absent for every rejected call.
    #[tokio::test]
    async fn apply_rejects_stale_and_empty_tokens_without_spawning() {
        let dir = scratch("stale-token");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let marker = dir.join("marker");
        let (script, _argv_file) = apply_stub(&dir, "stale-mo", &marker);
        let home_str = home.to_string_lossy().into_owned();

        let _guard = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        unsafe { std::env::remove_var("MOLE_GUI_CLEAN_APPLY") };

        let scanner = CleanScanner::new();
        // No scan yet: nothing is fresh.
        match scanner
            .apply(script.clone(), home_str.clone(), false, "anything".to_owned())
            .await
        {
            Err(MoleError::StalePreview) => {}
            other => panic!("expected StalePreview before any scan, got {other:?}"),
        }

        let first = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("first preview");
        let second = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("second preview");
        assert_ne!(first.preview_token, second.preview_token, "every scan issues a fresh token");

        // The empty token and the superseded one are both stale.
        for stale in [String::new(), "  ".to_owned(), first.preview_token.clone()] {
            let label = stale.clone();
            match scanner
                .apply(script.clone(), home_str.clone(), true, stale)
                .await
            {
                Err(MoleError::StalePreview) => {}
                other => panic!("expected StalePreview for {label:?}, got {other:?}"),
            }
        }
        assert!(!marker.exists(), "a stale or empty token never spawns");

        // The fresh token passes the token check and reaches the (closed)
        // gate: ApplyDisabled, still no spawn.
        match scanner
            .apply(script.clone(), home_str, false, second.preview_token)
            .await
        {
            Err(MoleError::ApplyDisabled) => {}
            other => panic!("expected ApplyDisabled for the fresh token, got {other:?}"),
        }
        assert!(!marker.exists(), "the closed gate never spawns");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Path validation happens before the token check.
    #[tokio::test]
    async fn apply_validates_paths() {
        let scanner = CleanScanner::new();
        assert!(matches!(
            scanner
                .apply("relative/mo".to_owned(), "/home".to_owned(), false, "t".to_owned())
                .await,
            Err(MoleError::RelativePath)
        ));
        assert!(matches!(
            scanner
                .apply("/bin/mo".to_owned(), "relative/home".to_owned(), false, "t".to_owned())
                .await,
            Err(MoleError::InvalidPath { .. })
        ));
    }

    /// With the feature compiled in and the env token set, a stub Mole (a
    /// non-Homebrew path, so no second token is needed) runs: the marker
    /// proves the stub — not the real Mole — was invoked, the report is
    /// parsed, and the applied preview is spent.
    #[cfg(feature = "destructive-clean")]
    #[tokio::test]
    async fn apply_runs_a_stub_and_parses_its_report() {
        let dir = scratch("apply-on");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let marker = dir.join("marker");
        let (script, argv_file) = apply_stub(&dir, "on-mo", &marker);
        let home_str = home.to_string_lossy().into_owned();

        let _guard = ENV_LOCK.lock().unwrap_or_else(|error| error.into_inner());
        unsafe { std::env::set_var("MOLE_GUI_CLEAN_APPLY", "1") };

        let scanner = CleanScanner::new();
        let preview = scanner
            .scan(script.clone(), home_str.clone())
            .await
            .expect("the preview runs");
        assert!(!marker.exists(), "the preview is a dry run; the stub apply did not run");
        assert!(clean_apply_available());

        let data = scanner
            .apply(script.clone(), home_str.clone(), false, preview.preview_token.clone())
            .await
            .expect("the apply runs");
        assert_eq!(data.status, CleanApplyStatus::Complete);
        assert_eq!(data.removed_label.as_deref(), Some("1.2GB"));
        assert_eq!(data.removed_bytes, Some(1_200_000_000));
        assert_eq!(data.item_count, 42);
        assert_eq!(data.summary.as_deref(), Some("Free space: 234.12GB (+1.2GB)"));
        assert!(!data.admin, "the direct run is not the admin session");
        assert_eq!(data.exit_code, 0);
        assert!(data.stderr_text.is_empty());
        assert!(data.stdout_text.contains("Cleanup complete"));
        assert!(marker.exists(), "the stub — not the real Mole — ran");
        assert_eq!(
            fs::read_to_string(&argv_file).expect("argv"),
            "clean\n",
            "the apply passes no --dry-run"
        );

        // The applied preview is spent: a second apply needs a fresh one.
        match scanner
            .apply(script, home_str, false, preview.preview_token)
            .await
        {
            Err(MoleError::StalePreview) => {}
            other => panic!("expected the spent token to be stale, got {other:?}"),
        }
        unsafe { std::env::remove_var("MOLE_GUI_CLEAN_APPLY") };
        let _ = fs::remove_dir_all(&dir);
    }

    // -----------------------------------------------------------------------
    // The whitelist pattern validator
    // -----------------------------------------------------------------------

    /// The editor validator: `~/…` keeps its shape, an absolute path inside
    /// the home normalizes to `~/…`, globs survive, and `/`, the home
    /// itself, `..`, relative, empty and multi-line values are rejected.
    #[test]
    fn validates_whitelist_patterns() {
        let home = "/Users/tester";
        let ok = |pattern: &str| {
            validate_whitelist_pattern(pattern.to_owned(), home.to_owned()).expect("valid pattern")
        };
        assert_eq!(ok("~/Library/Caches/foo"), "~/Library/Caches/foo");
        assert_eq!(ok("~/Library/Caches/"), "~/Library/Caches");
        assert_eq!(ok("~/Library/Mobile Documents*"), "~/Library/Mobile Documents*");
        assert_eq!(ok("/Users/tester/Library/Caches/foo"), "~/Library/Caches/foo");
        assert_eq!(ok("/Users/tester/Library/Mobile Documents*"), "~/Library/Mobile Documents*");
        assert_eq!(ok("/opt/homebrew/Cellar/x*"), "/opt/homebrew/Cellar/x*");
        assert_eq!(ok("/opt/homebrew"), "/opt/homebrew");
        assert_eq!(ok("/Users/testerX/Elsewhere"), "/Users/testerX/Elsewhere");

        for bad in [
            "/",
            "",
            "   ",
            "relative/path",
            "/Users/tester",
            "/Users/tester/",
            "~",
            "~/",
            "~/Library/../..",
            "/Users/tester/Library/../../etc",
            "a\nb",
            "Library/Caches/*",
        ] {
            assert!(
                matches!(
                    validate_whitelist_pattern(bad.to_owned(), home.to_owned()),
                    Err(MoleError::InvalidPath { .. })
                ),
                "expected a rejection for {bad:?}"
            );
        }

        // A relative or empty home is rejected before the pattern matters.
        assert!(matches!(
            validate_whitelist_pattern("~/Library".to_owned(), String::new()),
            Err(MoleError::InvalidPath { .. })
        ));
        assert!(matches!(
            validate_whitelist_pattern("~/Library".to_owned(), "Users/tester".to_owned()),
            Err(MoleError::InvalidPath { .. })
        ));
    }

    /// A validated pattern feeds `add_whitelist` without duplicates: the
    /// normalized `~/…` form added twice — through the validator and
    /// directly — stays a single entry, exactly as before.
    #[test]
    fn validate_then_add_does_not_duplicate() {
        let dir = scratch("validate-add");
        let file = dir.join(".config/mole/whitelist");
        let file_str = file.to_string_lossy().into_owned();

        let pattern =
            validate_whitelist_pattern("/Users/tester/Library/Caches/foo".to_owned(), "/Users/tester".to_owned())
                .expect("valid");
        assert_eq!(pattern, "~/Library/Caches/foo");

        let first = add_whitelist(file_str.clone(), pattern.clone()).expect("add");
        assert_eq!(first, vec!["~/Library/Caches/foo".to_owned()]);
        let again = add_whitelist(file_str.clone(), pattern).expect("duplicate add");
        assert_eq!(again, vec!["~/Library/Caches/foo".to_owned()], "no duplicate");
        let direct = add_whitelist(file_str.clone(), "~/Library/Caches/foo".to_owned()).expect("direct dup");
        assert_eq!(direct, vec!["~/Library/Caches/foo".to_owned()]);
        let text = fs::read_to_string(&file).expect("text");
        assert_eq!(text.matches("~/Library/Caches/foo").count(), 1, "one line in the file: {text:?}");
        let _ = fs::remove_dir_all(&dir);
    }
}