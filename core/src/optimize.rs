//! Optimize preview and apply report from `mo optimize`.
//!
//! `mo optimize --dry-run` prints the human-readable recommendation text;
//! plain `mo optimize` runs the whole task set — the CLI asks for
//! administrator rights itself through its own dialog and skips the
//! sudo-requiring tasks when they are refused, so the GUI never runs sudo.
//! There is no JSON output, no per-task selection (`--select` is rejected)
//! and the whitelist management is interactive, so this module only runs the
//! two invocations and parses their text report.
//!
//! The report is a sequence of task blocks: a `➤ Name` header followed by
//! indented lines painted with a status glyph (`○` planned, `✓` success,
//! `◎` attention, `☻` error, `-` unavailable, `•`/`⊙`/`⚙` information). A
//! non-zero exit does not discard the report: an apply run may exit 1 over a
//! failed task while its stdout still carries the valid report, so the
//! parsed data travels with the exit status and stderr, and an error is
//! raised only when nothing could be parsed.

use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use tokio::{process::Command, sync::watch, time::timeout};

use crate::{launch_error, strip_ansi, MoleError, CHILD_PATH};

/// A full optimize dry run walks every task and can be slow; bound it like
/// the other scans. The apply really works and gets its own, larger budget.
const OPTIMIZE_PREVIEW_TIMEOUT_SECS: u64 = 300;
const OPTIMIZE_APPLY_TIMEOUT_SECS: u64 = 1800;

// The glyphs Mole 1.77.0 paints its report lines with.
/// The task header marker (`➤ Name`).
const TASK_MARKER: char = '\u{27a4}';
/// The planned / dry-run line marker (`○`).
const PLANNED_MARKER: char = '\u{25cb}';
/// The success line markers (`✓`; Mole 1.77.0 has also printed `✔`).
const SUCCESS_MARKERS: [char; 2] = ['\u{2713}', '\u{2714}'];
/// The attention / warning line marker (`◎`).
const ATTENTION_MARKER: char = '\u{25ce}';
/// The error line marker (`☻`).
const FAILED_MARKER: char = '\u{263b}';
/// The information line markers (`•`, `⊙`, `⚙`).
const INFO_MARKERS: [char; 3] = ['\u{2022}', '\u{2299}', '\u{2699}'];

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// The status glyph of one report line.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum OptimizeLineKind {
    /// `○` — the dry-run plan marker: the task would do this.
    Planned,
    /// `✓` / `✔` — the task reported success.
    Success,
    /// `◎` — attention / warning.
    Attention,
    /// `-` — unavailable: no supported path, wrong OS version, unreadable.
    Unavailable,
    /// `☻` — the task reported an error.
    Failed,
    /// `•` / `⊙` / `⚙`, or a plain continuation line — information.
    Info,
}

/// One line of a task's report.
#[derive(uniffi::Record, Clone, Debug)]
pub struct OptimizeLine {
    pub kind: OptimizeLineKind,
    pub text: String,
}

/// One `➤ Name` task block of the report.
#[derive(uniffi::Record, Clone, Debug)]
pub struct OptimizeTask {
    pub name: String,
    pub lines: Vec<OptimizeLine>,
}

/// One `mo optimize` run: the `--dry-run` preview or the apply report.
#[derive(uniffi::Record, Clone, Debug)]
pub struct OptimizePreviewData {
    pub tasks: Vec<OptimizeTask>,
    /// The non-empty lines before the first task — the CLI's system-health,
    /// memory-pressure and performance-diagnosis block — kept as printed
    /// (ANSI-free, trimmed), glyphs included.
    pub notes: Vec<String>,
    /// The lines of the summary block between the `=====` marker lines.
    pub summary_lines: Vec<String>,
    /// The ANSI-free stdout, kept for diagnostics.
    pub stdout_text: String,
    /// True for the `--dry-run` preview; false for the apply run.
    pub is_dry_run: bool,
    /// The exit status string when the child exited non-zero.
    pub exit_status: Option<String>,
    /// The ANSI-free stderr of the run.
    pub stderr_text: String,
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

/// Runs one `mo optimize` invocation and cancels it on demand.
///
/// Each run gets its own scanner object, so cancelling one never poisons the
/// next: `cancel()` latches the watch channel and the running child is killed
/// when the run future is dropped (`kill_on_drop`).
#[derive(uniffi::Object)]
pub struct OptimizeScanner {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl OptimizeScanner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    /// Cancel the running run. The child is killed and `run` returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Run `mo optimize` (`dry_run` false — the apply) or
    /// `mo optimize --dry-run` (true — the preview) for `home` (absolute; the
    /// application passes the real `$HOME`, the tests pass an isolated one).
    pub async fn run(&self, executable: String, home: String, dry_run: bool) -> Result<OptimizePreviewData, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if home.is_empty() || !Path::new(&home).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the optimize home must be absolute".to_owned(),
            });
        }

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the run future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_optimize(&executable, &home, dry_run) => result,
        }
    }
}

// ---------------------------------------------------------------------------
// Child process
// ---------------------------------------------------------------------------

async fn run_optimize(
    executable: &str,
    home: &str,
    dry_run: bool,
) -> Result<OptimizePreviewData, MoleError> {
    let mut args: Vec<&str> = vec!["optimize"];
    if dry_run {
        args.push("--dry-run");
    }
    let mut command = Command::new(executable);
    command
        .args(&args)
        .env("PATH", CHILD_PATH)
        .env("HOME", home)
        .env("USER", child_user(
            std::env::var("USER").ok(),
            std::env::var("LOGNAME").ok(),
            home,
        ))
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let timeout_secs = if dry_run {
        OPTIMIZE_PREVIEW_TIMEOUT_SECS
    } else {
        OPTIMIZE_APPLY_TIMEOUT_SECS
    };
    let output = timeout(Duration::from_secs(timeout_secs), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(launch_error)?;

    // The display text is kept in every outcome; on failure it also feeds the
    // error detail when stderr carries nothing.
    let stdout_text = strip_ansi(&String::from_utf8_lossy(&output.stdout));
    let stderr_text = strip_ansi(&String::from_utf8_lossy(&output.stderr));
    let parsed = parse_optimize(&stdout_text);
    let exit_status = if output.status.success() {
        None
    } else {
        Some(output.status.to_string())
    };

    // A non-zero exit loses the report only when there is nothing to parse:
    // an apply run may exit 1 over a failed task while its stdout still
    // carries the valid report, and that report is the point of the run. The
    // exit status and stderr travel with the data either way.
    if !output.status.success() && parsed.tasks.is_empty() && parsed.summary_lines.is_empty() {
        let detail = if stderr_text.trim().is_empty() {
            stdout_text.trim().to_owned()
        } else {
            stderr_text.trim().to_owned()
        };
        return Err(MoleError::Failed {
            status: exit_status.unwrap_or_default(),
            detail,
        });
    }

    Ok(OptimizePreviewData {
        tasks: parsed.tasks,
        notes: parsed.notes,
        summary_lines: parsed.summary_lines,
        stdout_text,
        is_dry_run: dry_run,
        exit_status,
        stderr_text,
    })
}

/// The child's `USER`: the parent's value when it carries one, otherwise the
/// account name behind the home directory. Mole's optimize script expands
/// `$USER` under `set -u` and compares it against the home owner, so a
/// missing or empty value either kills the run mid-task with an unbound
/// variable or silently decides the home permissions need repair.
pub fn child_user(env_user: Option<String>, env_logname: Option<String>, home: &str) -> String {
    for value in [env_user, env_logname] {
        if let Some(value) = value {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    let name = home.rsplit('/').next().unwrap_or_default().trim();
    if name.is_empty() {
        "root".to_owned()
    } else {
        name.to_owned()
    }
}

// ---------------------------------------------------------------------------
// Parsing the text report
// ---------------------------------------------------------------------------

/// The outcome of parsing a `mo optimize` text report.
#[derive(Debug, Default)]
pub struct ParsedOptimize {
    pub tasks: Vec<OptimizeTask>,
    pub notes: Vec<String>,
    pub summary_lines: Vec<String>,
}

/// Parse the report text (ANSI already stripped). A `➤ Name` line opens a
/// task; the glyph lines that follow belong to it. Non-empty lines before the
/// first task are the CLI's notes block, kept as printed. The summary block
/// sits between `=====` marker lines and is collected verbatim; the closing
/// marker ends the report — the tail is ignored, so it never becomes notes
/// and never opens a phantom task. A glyph-less non-empty line is kept as
/// [`OptimizeLineKind::Info`] — it is either a plain note ("Performance
/// diagnosis") or a wrapped task line. A marker with no name opens no task.
/// Nothing panics on any shape.
pub fn parse_optimize(text: &str) -> ParsedOptimize {
    let mut parsed = ParsedOptimize::default();
    let mut current: Option<OptimizeTask> = None;
    let mut in_summary = false;
    let mut summary_closed = false;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        // Once the summary block has closed, the report is over: the tail is
        // ignored.
        if summary_closed {
            continue;
        }
        // The summary block sits between `=====` marker lines; the first one
        // also closes any open task, the second ends the report.
        if trimmed.starts_with("====") {
            if let Some(task) = current.take() {
                parsed.tasks.push(task);
            }
            if in_summary {
                summary_closed = true;
            }
            in_summary = !in_summary;
            continue;
        }
        if in_summary {
            parsed.summary_lines.push(trimmed.to_owned());
            continue;
        }
        if trimmed.starts_with(TASK_MARKER) {
            let name = trimmed[TASK_MARKER.len_utf8()..].trim();
            if name.is_empty() {
                continue;
            }
            if let Some(task) = current.take() {
                parsed.tasks.push(task);
            }
            current = Some(OptimizeTask {
                name: name.to_owned(),
                lines: Vec::new(),
            });
            continue;
        }
        match current.as_mut() {
            Some(task) => {
                let (kind, text) = match classify_glyph(trimmed) {
                    GlyphOutcome::Line(kind, text) => (kind, text),
                    // A known glyph with nothing after it is noise.
                    GlyphOutcome::Bare => continue,
                    // No known glyph: a plain note or a wrapped task line.
                    GlyphOutcome::Unknown => (OptimizeLineKind::Info, trimmed.to_owned()),
                };
                task.lines.push(OptimizeLine { kind, text });
            }
            // Before the first task: the notes block, kept as printed.
            None => parsed.notes.push(trimmed.to_owned()),
        }
    }

    if let Some(task) = current.take() {
        parsed.tasks.push(task);
    }
    parsed
}

/// The outcome of reading a report line's leading glyph.
enum GlyphOutcome {
    /// A known glyph with text: the classified line.
    Line(OptimizeLineKind, String),
    /// A known glyph with nothing after it: noise, dropped.
    Bare,
    /// No known glyph: the caller keeps the line as information.
    Unknown,
}

/// The kind and text of a report line from its leading glyph. The `-`
/// marker only counts when the rest of the line is empty or starts with
/// whitespace, so a hyphenated prose line is not mistaken for an unavailable
/// task.
fn classify_glyph(line: &str) -> GlyphOutcome {
    let mut chars = line.chars();
    let Some(first) = chars.next() else {
        return GlyphOutcome::Unknown;
    };
    let rest: String = chars.collect();
    let text = rest.trim();
    let kind = if first == PLANNED_MARKER {
        OptimizeLineKind::Planned
    } else if SUCCESS_MARKERS.contains(&first) {
        OptimizeLineKind::Success
    } else if first == ATTENTION_MARKER {
        OptimizeLineKind::Attention
    } else if first == FAILED_MARKER {
        OptimizeLineKind::Failed
    } else if first == '-' && (text.is_empty() || rest.starts_with(char::is_whitespace)) {
        OptimizeLineKind::Unavailable
    } else if INFO_MARKERS.contains(&first) {
        OptimizeLineKind::Info
    } else {
        return GlyphOutcome::Unknown;
    };
    if text.is_empty() {
        return GlyphOutcome::Bare;
    }
    GlyphOutcome::Line(kind, text.to_owned())
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf};

    fn fixture(name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../docs/cli-fixtures/1.77.0")
            .join(name)
    }

    /// A uniquely named scratch home for the process-launching tests.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-optimize-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn write_script(dir: &Path, name: &str, body: &str) -> String {
        let path = dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write script");
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod script");
        path.to_string_lossy().into_owned()
    }

    /// The packaged fixture parses into its 19 task blocks with the exact
    /// glyph kinds, the notes block and the summary lines the CLI produced.
    #[test]
    fn parses_the_fixture_report() {
        let text = fs::read_to_string(fixture("optimize.stdout.txt")).expect("fixture readable");
        let parsed = parse_optimize(&text);

        assert_eq!(parsed.tasks.len(), 19);

        let finder = &parsed.tasks[0];
        assert_eq!(finder.name, "Finder Cache Refresh");
        assert_eq!(finder.lines.len(), 2);
        assert_eq!(finder.lines[0].kind, OptimizeLineKind::Planned);
        assert_eq!(finder.lines[0].text, "QuickLook thumbnails refreshed");
        assert_eq!(finder.lines[1].kind, OptimizeLineKind::Planned);
        assert_eq!(finder.lines[1].text, "Icon services cache rebuilt");

        let database = parsed
            .tasks
            .iter()
            .find(|task| task.name == "Database Optimization")
            .expect("the task exists");
        assert_eq!(database.lines[0].kind, OptimizeLineKind::Attention);
        assert!(database.lines[0].text.starts_with("Close these apps"));

        let orphan_rules = parsed
            .tasks
            .iter()
            .find(|task| task.name == "Spotlight Orphan Rules")
            .expect("the task exists");
        assert_eq!(orphan_rules.lines[0].kind, OptimizeLineKind::Attention);

        let notifications = parsed
            .tasks
            .iter()
            .find(|task| task.name == "Notifications")
            .expect("the task exists");
        assert_eq!(notifications.lines[0].kind, OptimizeLineKind::Unavailable);
        assert!(notifications.lines[0].text.contains("unavailable"));

        // The notes block keeps the CLI's own lines as printed, glyphs and
        // all, from the title through the performance diagnosis.
        assert_eq!(parsed.notes.len(), 6);
        assert_eq!(parsed.notes[0], "Optimize");
        assert!(parsed.notes[1].starts_with("○ DRY RUN MODE"));
        assert!(parsed.notes[2].starts_with("⚙ System"));
        assert!(parsed.notes[3].starts_with("◎ Memory is tight"));
        assert_eq!(parsed.notes[4], "Performance diagnosis");
        assert!(parsed.notes[5].starts_with("✓ No sustained"));

        assert_eq!(parsed.summary_lines, vec![
            "Dry Run Complete, No Changes Made",
            "Would apply 2 optimizations",
            "12 unchanged | 2 skipped | 2 unavailable | 1 failed",
            "Run without --dry-run to apply these changes",
        ]);
    }

    /// Every glyph maps to its kind, `✔` counts as success, the `-` marker
    /// needs a space after it, and a bare marker carries no line.
    #[test]
    fn maps_every_glyph_kind() {
        let text = "\
➤ T
  ○ planned step
  ✓ success step
  ✔ alternate success
  ◎ attention step
  ☻ failed step
  - unavailable step
  • info step
  ⊙ info step two
  ⚙ info step three
  plain continuation
➤ Second
  ○ another
";
        let parsed = parse_optimize(text);
        assert_eq!(parsed.tasks.len(), 2);
        let kinds: Vec<OptimizeLineKind> =
            parsed.tasks[0].lines.iter().map(|line| line.kind).collect();
        assert_eq!(kinds, vec![
            OptimizeLineKind::Planned,
            OptimizeLineKind::Success,
            OptimizeLineKind::Success,
            OptimizeLineKind::Attention,
            OptimizeLineKind::Failed,
            OptimizeLineKind::Unavailable,
            OptimizeLineKind::Info,
            OptimizeLineKind::Info,
            OptimizeLineKind::Info,
            OptimizeLineKind::Info,
        ]);
        assert_eq!(parsed.tasks[0].lines[9].text, "plain continuation");
        assert_eq!(parsed.tasks[1].lines[0].text, "another");

        // A hyphenated prose line is not an unavailable marker.
        let prose = parse_optimize("➤ P\n  -hyphenated word\n");
        assert_eq!(prose.tasks[0].lines[0].kind, OptimizeLineKind::Info);

        // A bare marker carries nothing to show.
        let bare = parse_optimize("➤ B\n  ○\n  ✓ \n");
        assert!(bare.tasks[0].lines.is_empty());
    }

    /// ANSI paint is stripped before the parser sees the text; a painted
    /// fixture parses like a plain one.
    #[test]
    fn ansi_is_stripped_before_parsing() {
        let painted = "\u{1b}[32m➤ T\u{1b}[0m\n  \u{1b}[2m○ step\u{1b}[0m\n";
        let cleaned = crate::strip_ansi(painted);
        let parsed = parse_optimize(&cleaned);
        assert_eq!(parsed.tasks.len(), 1);
        assert_eq!(parsed.tasks[0].name, "T");
        assert_eq!(parsed.tasks[0].lines[0].kind, OptimizeLineKind::Planned);
        assert_eq!(parsed.tasks[0].lines[0].text, "step");
    }

    /// Empty and garbage output never panics: they simply carry nothing.
    #[test]
    fn garbage_and_empty_output_never_panic() {
        let empty = parse_optimize("");
        assert!(empty.tasks.is_empty());
        assert!(empty.notes.is_empty());
        assert!(empty.summary_lines.is_empty());

        let garbage = parse_optimize("random words\nmore words\n\n\n");
        assert!(garbage.tasks.is_empty());
        assert!(garbage.summary_lines.is_empty());
        assert_eq!(garbage.notes, vec!["random words", "more words"]);

        // A header with no name opens no task; a named header with no lines
        // is still a task.
        let strays = parse_optimize("➤\n➤   \n➤ Real\n");
        assert_eq!(strays.tasks.len(), 1);
        assert_eq!(strays.tasks[0].name, "Real");
        assert!(strays.tasks[0].lines.is_empty());

        // A marker inside the summary block is not a task header.
        let summary = parse_optimize("=====\n➤ Inside Summary\n=====\n");
        assert!(summary.tasks.is_empty());
        assert_eq!(summary.summary_lines, vec!["➤ Inside Summary"]);
    }

    /// The summary block is collected between the `=====` markers; an
    /// unclosed block collects everything after the opening marker.
    #[test]
    fn summary_block_is_collected_between_the_markers() {
        let text = "\
➤ T
  ○ step
======================================================================
Dry Run Complete, No Changes Made
Would apply 2 optimizations
======================================================================
trailing junk after the closing marker
➤ Phantom Task
  ○ never parsed
=====
";
        let parsed = parse_optimize(text);
        assert_eq!(parsed.tasks.len(), 1, "the tail opens no phantom task");
        assert_eq!(parsed.summary_lines, vec![
            "Dry Run Complete, No Changes Made",
            "Would apply 2 optimizations",
        ]);
        assert!(parsed.notes.is_empty(),
            "the tail never becomes notes: {:?}", parsed.notes);

        let unclosed = parse_optimize("=====\na\nb\n");
        assert_eq!(unclosed.summary_lines, vec!["a", "b"]);
    }

    /// End to end through the scanner: the child receives `optimize
    /// --dry-run` (or plain `optimize` for the apply) as argv with the given
    /// HOME and a non-empty USER.
    #[tokio::test]
    async fn scanner_passes_argv_home_and_user() {
        let dir = scratch("argv");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let home_file = dir.join("home-env").to_string_lossy().into_owned();
        let user_file = dir.join("user-env").to_string_lossy().into_owned();
        let home_str = home.to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &r#"
printf '%s\n' "$@" > "{argv}"
printf '%s' "$HOME" > "{homef}"
printf '%s' "$USER" > "{userf}"
printf '➤ T\n  ○ step\n'
"#
            .replace("{argv}", &argv_file)
            .replace("{homef}", &home_file)
            .replace("{userf}", &user_file),
        );

        let preview = OptimizeScanner::new()
            .run(script.clone(), home_str.clone(), true)
            .await
            .expect("preview succeeds");
        assert_eq!(
            fs::read_to_string(&argv_file).expect("argv"),
            "optimize\n--dry-run\n",
            "the dry run adds the flag"
        );
        assert_eq!(
            fs::read_to_string(&home_file).expect("home env"),
            home.to_string_lossy(),
            "the child HOME is the explicit parameter"
        );
        assert!(preview.is_dry_run);
        assert_eq!(preview.tasks.len(), 1);
        assert!(preview.exit_status.is_none());
        assert!(preview.stderr_text.is_empty());

        let apply = OptimizeScanner::new()
            .run(script, home_str, false)
            .await
            .expect("apply succeeds");
        assert_eq!(
            fs::read_to_string(&argv_file).expect("argv"),
            "optimize\n",
            "the apply runs the whole set"
        );
        assert!(!apply.is_dry_run);

        // The child always carries a USER: the parent's when it has one, the
        // home's account name otherwise.
        let written_user = fs::read_to_string(&user_file).expect("user env");
        match std::env::var("USER").ok().filter(|value| !value.is_empty()) {
            Some(expected) => assert_eq!(written_user, expected),
            None => assert_eq!(written_user,
                               home.to_string_lossy().rsplit('/').next().unwrap_or_default()),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// A non-zero exit keeps a parsed report: the apply may exit 1 over a
    /// failed task while its stdout is the valid report. The exit status and
    /// stderr travel with the data.
    #[tokio::test]
    async fn non_zero_exit_keeps_a_parsed_report() {
        let dir = scratch("exit-keeps");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(
            &dir,
            "failed-task-mo",
            r#"
printf '➤ T\n  ☻ boom\n  ○ step\n'
printf 'warned\n' >&2
printf '=====\nSummary here\n'
exit 1
"#,
        );

        let data = OptimizeScanner::new()
            .run(script, home.to_string_lossy().into_owned(), false)
            .await
            .expect("the report survives the exit");
        assert!(!data.is_dry_run);
        assert_eq!(data.tasks.len(), 1);
        assert_eq!(data.tasks[0].lines[0].kind, OptimizeLineKind::Failed);
        assert_eq!(data.tasks[0].lines[0].text, "boom");
        assert_eq!(data.summary_lines, vec!["Summary here"]);
        assert!(data
            .exit_status
            .as_deref()
            .is_some_and(|status| status.contains('1')));
        assert_eq!(data.stderr_text, "warned\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A non-zero exit with nothing to parse becomes `Failed` with the
    /// (ANSI-free) stderr detail, or the stdout text when stderr carries
    /// nothing.
    #[tokio::test]
    async fn non_zero_exit_without_a_report_fails() {
        let dir = scratch("exit-fails");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let home_str = home.to_string_lossy().into_owned();

        let stderr_script = write_script(
            &dir,
            "broken-mo",
            r#"
printf 'could not do anything\n'
printf '\033[31moptimize broke\033[0m\n' >&2
exit 2
"#,
        );
        match OptimizeScanner::new().run(stderr_script, home_str.clone(), true).await {
            Err(MoleError::Failed { status, detail }) => {
                assert!(status.contains('2'), "the exit status is kept: {status}");
                assert_eq!(detail, "optimize broke", "ANSI-free stderr detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }

        // A stdout warning with no stderr feeds the detail from stdout.
        let stdout_script = write_script(
            &dir,
            "quiet-broken-mo",
            "printf 'broken quietly\n'\nexit 1\n",
        );
        match OptimizeScanner::new().run(stdout_script, home_str, true).await {
            Err(MoleError::Failed { detail, .. }) => {
                assert_eq!(detail, "broken quietly", "stdout feeds the detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Empty output on a successful exit is not an error: it is simply
    /// nothing to show.
    #[tokio::test]
    async fn empty_output_is_not_an_error() {
        let dir = scratch("empty");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(&dir, "quiet-mo", "printf ''");

        let data = OptimizeScanner::new()
            .run(script, home.to_string_lossy().into_owned(), true)
            .await
            .expect("an empty successful run is fine");
        assert!(data.tasks.is_empty());
        assert!(data.notes.is_empty());
        assert!(data.summary_lines.is_empty());
        assert!(data.stdout_text.is_empty());
        assert!(data.exit_status.is_none());
        assert!(data.stderr_text.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }

    /// Cancelling kills the child: the run returns `Cancelled` and the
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

        let scanner = OptimizeScanner::new();
        let task_scanner = scanner.clone();
        let task = tokio::spawn(async move {
            task_scanner
                .run(script, home.to_string_lossy().into_owned(), false)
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
    async fn run_validates_paths() {
        let scanner = OptimizeScanner::new();
        assert!(matches!(
            scanner.run("relative/mo".to_owned(), "/home".to_owned(), true).await,
            Err(MoleError::RelativePath)
        ));
        assert!(matches!(
            scanner.run("/bin/mo".to_owned(), "relative/home".to_owned(), false).await,
            Err(MoleError::InvalidPath { .. })
        ));
        assert!(matches!(
            scanner.run("/bin/mo".to_owned(), String::new(), true).await,
            Err(MoleError::InvalidPath { .. })
        ));
    }

    /// The child USER falls back through the environment to the home's
    /// account name, and a bare root home becomes `root`.
    #[test]
    fn child_user_falls_back_to_the_home_account() {
        assert_eq!(child_user(Some(" alice ".into()), None, "/Users/alice"), "alice");
        assert_eq!(child_user(None, Some("bob".into()), "/Users/bob"), "bob");
        assert_eq!(child_user(Some("  ".into()), Some(String::new()), "/Users/carol"), "carol");
        assert_eq!(child_user(None, None, "/Users/dave"), "dave");
        assert_eq!(child_user(None, None, "/"), "root");
        assert_eq!(child_user(Some(String::new()), None, "/"), "root");
    }
}