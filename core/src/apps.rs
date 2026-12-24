//! Application catalog and uninstall preview from `mo uninstall`.
//!
//! `mo uninstall --list` prints a JSON array of the installed applications;
//! `mo uninstall --dry-run NAME` prints the human-readable plan of the files
//! that removing NAME would touch. This module runs both (argv array without a
//! shell, controlled PATH, explicit `HOME`/`USER`, stdin null, `kill_on_drop`,
//! a timeout and cancellation through a watch channel that kills the child)
//! and parses their output into typed records.
//!
//! The GUI removes confirmed objects through the system Trash only — the CLI's
//! own removal path is never invoked from here. A Homebrew Cask stays
//! preview-only: the CLI would route its removal through `brew uninstall`,
//! which the Trash-only requirement excludes, so the interface offers the
//! Cask preview without an apply step.
//!
//! Paths in a preview are kept exactly as the CLI printed them, including a
//! `~/` prefix: expanding the home is the interface's job (it owns the home
//! and its test seams), and the apply-time re-checks demand an absolute path.

use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use serde::Deserialize;
use tokio::{process::Command, sync::watch, time::timeout};

use crate::{launch_error, strip_ansi, MoleError, CHILD_PATH};

/// The catalog list and a dry-run preview can both be slow (Mole walks the
/// whole system); bound them like the clean scan.
const APPS_TIMEOUT_SECS: u64 = 180;
/// The marker of the preview's per-app header line (`◎ <name> · <size>`).
const APP_MARKER: char = '\u{25ce}';
/// The markers of the preview's item lines; Mole 1.77.0 prints `✓` and other
/// versions have printed `✔`.
const ITEM_MARKERS: [char; 2] = ['\u{2713}', '\u{2714}'];
/// The `name · size` separator of the preview lines and the trailing marker
/// the CLI paints on a Homebrew Cask header.
const SIZE_SEPARATOR: &str = " \u{00b7} ";
const BREW_MARKER: &str = " [Brew]";

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// One entry of `mo uninstall --list`.
///
/// `size_bytes` is the size behind the CLI's own display string when it is one
/// this module understands (`139KB`, `153.6MB`, `0B`); `--`, empty or an
/// unknown mnemonic keeps the label and carries no bytes. `bundle_id` is
/// optional: Mole does not report one for every application.
#[derive(uniffi::Record, Clone, Debug)]
pub struct AppEntry {
    pub name: String,
    pub bundle_id: Option<String>,
    pub source: String,
    pub uninstall_name: String,
    pub path: String,
    pub size_label: String,
    pub size_bytes: Option<i64>,
}

/// One file an `mo uninstall --dry-run` preview would remove. `path` keeps
/// the CLI's spelling, including a `~/` prefix; `size_bytes` follows the same
/// rule as [`AppEntry::size_bytes`].
#[derive(uniffi::Record, Clone, Debug)]
pub struct AppRemovalItem {
    pub path: String,
    pub size_label: String,
    pub size_bytes: Option<i64>,
}

/// One `mo uninstall --dry-run NAME` preview.
#[derive(uniffi::Record, Clone, Debug)]
pub struct AppRemovalPreview {
    /// The name the preview's own `◎` header carries (its trailing ` [Brew]`
    /// marker stripped); empty when the output has no header.
    pub app_name: String,
    /// How many `◎ name · size` headers the output carried — one per matched
    /// application. More than one means the name matched several apps and the
    /// plan is ambiguous (other apps' bundles ride along); the interface
    /// refuses to confirm such a preview. The `◎ Matched N app(s):` line has
    /// no separator and does not count.
    pub matched_count: u32,
    pub items: Vec<AppRemovalItem>,
    /// Sum of the item sizes this module understood; unknown sizes add
    /// nothing.
    pub total_bytes: i64,
    /// The ANSI-free dry-run text, kept for diagnostics.
    pub stdout_text: String,
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

/// Runs one `mo uninstall` invocation and cancels it on demand.
///
/// Each operation gets its own scanner object, so cancelling one never
/// poisons the next: `cancel()` latches the watch channel and the running
/// child is killed when the operation future is dropped (`kill_on_drop`).
#[derive(uniffi::Object)]
pub struct AppsScanner {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl AppsScanner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    /// Cancel the running operation. The child is killed and the call returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Run `mo uninstall --list` and parse its JSON array. The executable
    /// must be absolute.
    pub async fn list(&self, executable: String) -> Result<Vec<AppEntry>, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_list(&executable) => result,
        }
    }

    /// Run `mo uninstall --dry-run NAME` and parse the preview. The
    /// executable must be absolute and the name must not be empty.
    pub async fn preview(&self, executable: String, uninstall_name: String) -> Result<AppRemovalPreview, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if uninstall_name.trim().is_empty() {
            return Err(MoleError::InvalidPath {
                detail: "the uninstall name must not be empty".to_owned(),
            });
        }

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            result = run_preview(&executable, &uninstall_name) => result,
        }
    }
}

// ---------------------------------------------------------------------------
// Privileged Trash move (B1)
// ---------------------------------------------------------------------------

/// The Trash move of objects the user cannot move alone (a root-owned
/// container, an immutable flag): one pty sudo session — the same mechanism
/// Clean uses — that authenticates with `sudo -v` and renames every object
/// into the Trash. The script is a constant; the trash directory and every
/// path travel as positional argv elements after it, never interpolated, so a
/// path with spaces or shell metacharacters cannot inject. A name collision
/// gets a numeric suffix instead of overwriting an existing Trash item.
const ADMIN_TRASH_SCRIPT: &str = r#"dest="$1"; shift
mkdir -p "$dest" || exit 3
for p in "$@"; do
  name=${p##*/}
  [ -n "$name" ] || name=item
  target="$dest/$name"
  i=1
  while [ -e "$target" ]; do target="$dest/$name-$i"; i=$((i+1)); done
  if /bin/mv -- "$p" "$target" 2>/dev/null; then printf 'moved: %s\n' "$p"; else printf 'failed: %s\n' "$p"; fi
done
"#;

/// The bound of one privileged Trash move: `sudo -v` plus a handful of
/// same-volume renames.
const ADMIN_TRASH_TIMEOUT_SECS: u64 = 300;

/// What one privileged Trash move did. A path counts as moved exactly when it
/// is gone afterwards — the session text is diagnostics, not the decision. A
/// refused sudo leaves every path in `failed`, so the caller marks them
/// skipped instead of pretending they were removed.
#[derive(uniffi::Record, Clone, Debug)]
pub struct AdminTrashResult {
    pub moved: Vec<String>,
    pub failed: Vec<String>,
    /// The merged session text (stdout + stderr of the pty), for diagnostics.
    pub text: String,
    pub cancelled: bool,
}

/// Move `paths` to `home/.Trash` through the privileged pty session. Each
/// path must be absolute and free of `..`; `/` and the home itself are
/// refused. The caller has already run the apply-time gates — this function
/// renames and decides nothing about protected roots.
#[uniffi::export(async_runtime = "tokio")]
pub async fn admin_trash(paths: Vec<String>, home: String) -> Result<AdminTrashResult, MoleError> {
    if home.is_empty() || !Path::new(&home).is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the trash home must be absolute".to_owned(),
        });
    }
    let validated = validate_admin_paths(&paths, &home)?;
    if validated.is_empty() {
        return Ok(AdminTrashResult {
            moved: Vec::new(),
            failed: Vec::new(),
            text: String::new(),
            cancelled: false,
        });
    }

    let trash = format!("{}/.Trash", home.trim_end_matches('/'));
    // `sh -c SCRIPT name args…` makes `name` the shell's `$0`; the script
    // reads the trash directory as `$1`, so a placeholder takes `$0`.
    let mut shell_args = vec![
        "-c".to_owned(),
        ADMIN_TRASH_SCRIPT.to_owned(),
        "mole-gui-trash".to_owned(),
        trash,
    ];
    shell_args.extend(validated.iter().cloned());
    let session = crate::sudo::PtySession {
        argv: crate::sudo::sudo_session_argv("/bin/sh", &shell_args),
        env: crate::sudo::sudo_session_env(&home),
        timeout: Duration::from_secs(ADMIN_TRASH_TIMEOUT_SECS),
    };
    let (_sender, receiver) = watch::channel(false);
    let outcome = crate::sudo::run_pty_session_async(session, receiver).await?;

    // The decision is the filesystem, not the session text: an object that is
    // gone moved, one still there did not.
    let mut moved = Vec::new();
    let mut failed = Vec::new();
    if !outcome.cancelled {
        for path in &validated {
            if Path::new(path).exists() {
                failed.push(path.clone());
            } else {
                moved.push(path.clone());
            }
        }
    }
    Ok(AdminTrashResult {
        moved,
        failed,
        text: outcome.text,
        cancelled: outcome.cancelled,
    })
}

/// The path validation of a privileged Trash move: every path absolute,
/// without `..` or control characters, and neither `/` nor the home itself.
fn validate_admin_paths(paths: &[String], home: &str) -> Result<Vec<String>, MoleError> {
    let home_trimmed = home.trim_end_matches('/');
    let mut validated = Vec::new();
    for path in paths {
        let candidate = Path::new(path);
        let refusable = path.is_empty()
            || !candidate.is_absolute()
            || path.chars().any(|c| c == '\n' || c == '\0')
            || candidate
                .components()
                .any(|component| component == std::path::Component::ParentDir)
            || path.trim_end_matches('/').is_empty()
            || path.trim_end_matches('/') == home_trimmed;
        if refusable {
            return Err(MoleError::InvalidPath {
                detail: path.clone(),
            });
        }
        validated.push(path.clone());
    }
    Ok(validated)
}

// ---------------------------------------------------------------------------
// Child process
// ---------------------------------------------------------------------------

/// One Mole invocation with the shared environment: argv array (no shell),
/// the controlled PATH, the explicit `HOME`/`USER`, stdin null, `kill_on_drop`
/// and the timeout. A missing executable is `NotFound`; anything else that
/// prevents the launch carries the IO detail.
async fn run_mole(executable: &str, args: &[&str]) -> Result<std::process::Output, MoleError> {
    let mut command = Command::new(executable);
    command
        .args(args)
        .env("PATH", CHILD_PATH)
        .env("HOME", std::env::var("HOME").unwrap_or_default())
        .env("USER", std::env::var("USER").unwrap_or_default())
        .stdin(Stdio::null())
        .kill_on_drop(true);

    timeout(Duration::from_secs(APPS_TIMEOUT_SECS), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(launch_error)
}

/// The detail of a failed run: the (ANSI-free) stderr text, or the stdout
/// text when stderr carries nothing — Mole reports a missing application as
/// exit 1 with a warning on stdout.
fn failure_detail(status: &std::process::ExitStatus, stdout: &str, stderr: &str) -> MoleError {
    let stderr = strip_ansi(stderr);
    let detail = if stderr.trim().is_empty() {
        strip_ansi(stdout).trim().to_owned()
    } else {
        stderr.trim().to_owned()
    };
    MoleError::Failed {
        status: status.to_string(),
        detail,
    }
}

async fn run_list(executable: &str) -> Result<Vec<AppEntry>, MoleError> {
    let output = run_mole(executable, &["uninstall", "--list"]).await?;

    if !output.status.success() {
        return Err(failure_detail(
            &output.status,
            &String::from_utf8_lossy(&output.stdout),
            &String::from_utf8_lossy(&output.stderr),
        ));
    }

    // The record is JSON: parse the bytes strictly instead of replacing
    // invalid UTF-8 with U+FFFD, which would corrupt names and paths.
    let text = String::from_utf8(output.stdout).map_err(|error| MoleError::Parse {
        detail: format!("Mole returned invalid UTF-8 on stdout: {error}"),
    })?;
    parse_apps_list(&text)
}

async fn run_preview(executable: &str, uninstall_name: &str) -> Result<AppRemovalPreview, MoleError> {
    let output = run_mole(executable, &["uninstall", "--dry-run", uninstall_name]).await?;

    if !output.status.success() {
        return Err(failure_detail(
            &output.status,
            &String::from_utf8_lossy(&output.stdout),
            &String::from_utf8_lossy(&output.stderr),
        ));
    }

    let text = String::from_utf8(output.stdout).map_err(|error| MoleError::Parse {
        detail: format!("Mole returned invalid UTF-8 on stdout: {error}"),
    })?;
    parse_uninstall_preview(&text)
}

// ---------------------------------------------------------------------------
// Parsing the catalog list
// ---------------------------------------------------------------------------

/// Parse the stdout of `mo uninstall --list`: a JSON array of application
/// records. ANSI is stripped first; unknown fields are ignored and a missing
/// `bundle_id` is simply absent. An entry without a name or a path carries no
/// identity the interface could show or act on and is dropped. A payload that
/// is not one array (including broken JSON and invalid UTF-8) becomes
/// [`MoleError::Parse`].
pub fn parse_apps_list(text: &str) -> Result<Vec<AppEntry>, MoleError> {
    let cleaned = strip_ansi(text);
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        return Err(MoleError::Parse {
            detail: "Mole returned no app list".to_owned(),
        });
    }

    let raw: Vec<RawApp> = serde_json::from_str(trimmed)
        .map_err(|error| MoleError::Parse {
            detail: error.to_string(),
        })?;

    Ok(raw
        .into_iter()
        .filter_map(RawApp::into_entry)
        .collect())
}

/// One raw JSON record of the catalog list. Every field is optional so an
/// absent or future field never breaks the whole array; [`RawApp::into_entry`]
/// decides what an entry needs to carry.
#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawApp {
    name: Option<String>,
    bundle_id: Option<String>,
    source: Option<String>,
    uninstall_name: Option<String>,
    path: Option<String>,
    /// The CLI's display string for the size (`139KB`, `--`, …).
    size: Option<String>,
}

impl RawApp {
    fn into_entry(self) -> Option<AppEntry> {
        let name = self.name.filter(|name| !name.trim().is_empty())?;
        let path = self.path.filter(|path| !path.trim().is_empty())?;
        let size_label = self.size.unwrap_or_default();
        // The CLI matches applications by name, so an absent uninstall
        // name falls back to the name itself.
        let uninstall_name = self
            .uninstall_name
            .filter(|name| !name.trim().is_empty())
            .unwrap_or_else(|| name.clone());
        Some(AppEntry {
            name,
            bundle_id: self.bundle_id.filter(|id| !id.trim().is_empty()),
            source: self.source.unwrap_or_default(),
            uninstall_name,
            path,
            size_bytes: crate::clean::parse_size_label(&size_label),
            size_label,
        })
    }
}

// ---------------------------------------------------------------------------
// Parsing the uninstall preview
// ---------------------------------------------------------------------------

/// Parse the stdout of `mo uninstall --dry-run NAME`: the human-readable plan
/// with terminal escape sequences. ANSI is stripped first. The `◎` header
/// line names the preview (its trailing ` [Brew]` marker is stripped — the
/// interface badges the source itself); every `✓`/`✔` item line contributes
/// one [`AppRemovalItem`], split at the **last** `" · "` so a path may hold
/// spaces (and even further separators). Paths keep the CLI's spelling,
/// including `~/`; unknown sizes (`--`, empty, a line without a separator)
/// carry no bytes. `total_bytes` sums the understood item sizes. The number
/// of `◎ name · size` headers becomes [`AppRemovalPreview::matched_count`]
/// (the `◎ Matched N app(s):` line does not count). Empty output becomes
/// [`MoleError::Parse`].
pub fn parse_uninstall_preview(text: &str) -> Result<AppRemovalPreview, MoleError> {
    let cleaned = strip_ansi(text);
    if cleaned.trim().is_empty() {
        return Err(MoleError::Parse {
            detail: "Mole returned no uninstall preview".to_owned(),
        });
    }

    let mut app_name = String::new();
    let mut matched_count: u32 = 0;
    let mut items: Vec<AppRemovalItem> = Vec::new();
    let mut total_bytes = 0i64;

    for line in cleaned.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(header) = trimmed.strip_prefix(APP_MARKER) {
            // The per-app header carries `name · size`; the `◎ Matched N
            // app(s):` line has no separator and is not a name. Every real
            // header counts as one matched application; the first one names
            // the preview.
            if header.contains(SIZE_SEPARATOR) {
                matched_count = matched_count.saturating_add(1);
                if app_name.is_empty() {
                    app_name = app_header_name(header);
                }
            }
            continue;
        }
        let Some(body) = ITEM_MARKERS
            .iter()
            .find_map(|marker| trimmed.strip_prefix(*marker))
        else {
            continue;
        };
        let body = body.trim();
        let (path_part, size_part) = match body.rfind(SIZE_SEPARATOR) {
            Some(split) => (&body[..split], &body[split + SIZE_SEPARATOR.len()..]),
            None => (body, ""),
        };
        let path = path_part.trim();
        if path.is_empty() {
            continue;
        }
        let size_label = size_part.trim().to_owned();
        let size_bytes = crate::clean::parse_size_label(&size_label);
        total_bytes = total_bytes.saturating_add(size_bytes.unwrap_or(0));
        items.push(AppRemovalItem {
            path: path.to_owned(),
            size_label,
            size_bytes,
        });
    }

    Ok(AppRemovalPreview {
        app_name,
        matched_count,
        items,
        total_bytes,
        stdout_text: cleaned,
    })
}

/// The name of a `◎` header body: the text before the last `" · "` separator,
/// trimmed, with the CLI's trailing ` [Brew]` marker stripped.
fn app_header_name(header: &str) -> String {
    let trimmed = header.trim();
    let name = match trimmed.rfind(SIZE_SEPARATOR) {
        Some(split) => trimmed[..split].trim(),
        None => trimmed,
    };
    name.strip_suffix(BREW_MARKER)
        .unwrap_or(name)
        .trim()
        .to_owned()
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

    /// A uniquely named scratch directory for the process-launching tests.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-apps-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn write_script(dir: &Path, name: &str, body: &str) -> String {
        let path = dir.join(name);
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write script");
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod script");
        path.to_string_lossy().into_owned()
    }

    /// The packaged fixture parses into both entries with the exact names,
    /// bundle ids, sources, uninstall names, paths and sizes; the size of the
    /// Cask is understood as bytes.
    #[test]
    fn parses_apps_list_fixture() {
        let text = std::fs::read_to_string(fixture("apps.json")).expect("fixture readable");
        let entries = parse_apps_list(&text).expect("the array parses");

        assert_eq!(entries.len(), 2);
        let first = &entries[0];
        assert_eq!(first.name, "Mole Research Fixture");
        assert_eq!(first.bundle_id.as_deref(), Some("org.example.mole-research-fixture"));
        assert_eq!(first.source, "App");
        assert_eq!(first.uninstall_name, "Mole Research Fixture");
        assert_eq!(first.path, "/Users/example/Applications/Mole Research Fixture.app",
                   "a path with spaces survives");
        assert_eq!(first.size_label, "139KB");
        assert_eq!(first.size_bytes, Some(139_000));

        let second = &entries[1];
        assert_eq!(second.name, "Example Cask");
        assert_eq!(second.source, "Homebrew");
        assert_eq!(second.uninstall_name, "example-cask");
        assert_eq!(second.path, "/Applications/Example Cask.app");
        assert_eq!(second.size_label, "153.6MB");
        assert_eq!(second.size_bytes, Some(153_600_000));
    }

    /// Unknown fields are ignored, an absent or empty `bundle_id` stays
    /// absent, an absent uninstall name falls back to the name, and an entry
    /// without a name or a path is dropped instead of reaching the interface.
    #[test]
    fn apps_list_tolerates_unknown_fields_and_missing_bundle_id() {
        let text = r#"[
            {"name":"A","source":"App","path":"/Applications/A.app",
             "size":"4KB","future_field":{"a":[1]},"surprise":42},
            {"name":"B","bundle_id":"  ","path":"/Applications/B.app","size":"--"},
            {"name":"","path":"/Applications/C.app"},
            {"name":"D","path":""},
            {"name":"E","path":"/Applications/E.app","uninstall_name":"e-cask"}
        ]"#;
        let entries = parse_apps_list(text).expect("the array parses");

        assert_eq!(entries.len(), 3, "the identityless entries are dropped");
        assert_eq!(entries[0].name, "A");
        assert_eq!(entries[0].bundle_id, None, "an absent bundle_id is None");
        assert_eq!(entries[0].uninstall_name, "A", "the uninstall name falls back to the name");
        assert_eq!(entries[0].size_bytes, Some(4_000));
        assert_eq!(entries[1].name, "B");
        assert_eq!(entries[1].bundle_id, None, "a blank bundle_id is None");
        assert_eq!(entries[1].size_bytes, None, "`--` carries no bytes");
        assert_eq!(entries[2].uninstall_name, "e-cask");
    }

    /// Broken payloads become a typed parse error instead of a panic: empty
    /// output, non-JSON, a non-array top level and a scalar element.
    #[test]
    fn apps_list_rejects_broken_payloads() {
        for bad in [
            "",
            "   ",
            "not json",
            "{\"apps\":[]}",
            "[1,2,3]",
            "{\"name\":\"A\"}{\"name\":\"B\"}",
        ] {
            assert!(
                matches!(parse_apps_list(bad), Err(MoleError::Parse { .. })),
                "expected a parse error for {bad:?}"
            );
        }
    }

    /// The size display strings map to bytes through the shared label parser;
    /// `--`, empty and unknown shapes keep their label without bytes.
    #[test]
    fn apps_list_sizes_map_to_bytes() {
        let text = r#"[
            {"name":"a","path":"/a","size":"14.5MB"},
            {"name":"b","path":"/b","size":"1.12GB"},
            {"name":"c","path":"/c","size":"0B"},
            {"name":"d","path":"/d","size":"--"},
            {"name":"e","path":"/e","size":""},
            {"name":"f","path":"/f"}
        ]"#;
        let entries = parse_apps_list(text).expect("the array parses");
        assert_eq!(entries[0].size_bytes, Some(14_500_000));
        assert_eq!(entries[1].size_bytes, Some(1_120_000_000));
        assert_eq!(entries[2].size_bytes, Some(0));
        assert_eq!(entries[2].size_label, "0B");
        assert_eq!(entries[3].size_bytes, None);
        assert_eq!(entries[3].size_label, "--");
        assert_eq!(entries[4].size_bytes, None);
        assert_eq!(entries[4].size_label, "");
        assert_eq!(entries[5].size_bytes, None);
        assert_eq!(entries[5].size_label, "");
    }

    /// The packaged preview fixture parses: the app name, both items (the
    /// bundle path with spaces and the cache path keep the CLI's `~/`
    /// spelling), their sizes, the summed total and the ANSI-free stdout text.
    #[test]
    fn parses_uninstall_preview_fixture() {
        let text = std::fs::read_to_string(fixture("apps-preview.stdout.txt"))
            .expect("fixture readable");
        let preview = parse_uninstall_preview(&text).expect("the preview parses");

        assert_eq!(preview.app_name, "Mole Research Fixture");
        assert_eq!(preview.matched_count, 1,
                   "the `◎ Matched 1 app(s):` line has no separator and does not count");
        assert_eq!(preview.items.len(), 2);
        assert_eq!(preview.items[0].path, "~/Applications/Mole Research Fixture.app",
                   "the `~/` spelling is kept for the interface to expand");
        assert_eq!(preview.items[0].size_label, "139KB");
        assert_eq!(preview.items[0].size_bytes, Some(139_000));
        assert_eq!(preview.items[1].path, "~/Library/Caches/org.example.mole-research-fixture");
        assert_eq!(preview.items[1].size_bytes, Some(4_000));
        assert_eq!(preview.total_bytes, 143_000);
        assert!(!preview.stdout_text.contains('\u{1b}'), "ANSI is stripped");
        assert!(preview.stdout_text.contains("Dry run complete"),
                "the plan text is kept: {}", preview.stdout_text);
    }

    /// The Cask preview's `◎ Example Cask [Brew] · <total>` header names the
    /// app without the marker, and both `✓` lines parse: the bundle and the
    /// personal-data entry under the Cask's own container. The packaged
    /// fixture is an anonymized Mole 1.77.0 capture: the header carries the
    /// Cask's total size (the bundle plus its personal data), while the item
    /// lines carry their own sizes — the parser takes names from headers and
    /// bytes from item lines only, so the two never have to agree.
    #[test]
    fn cask_preview_marker_is_not_part_of_the_name() {
        let text = std::fs::read_to_string(fixture("apps-cask-preview.stdout.txt"))
            .expect("fixture readable");
        let preview = parse_uninstall_preview(&text).expect("the preview parses");

        assert_eq!(preview.app_name, "Example Cask");
        assert_eq!(preview.matched_count, 1);
        assert_eq!(preview.items.len(), 2,
                   "the bundle and the personal-data entry both parse");
        assert_eq!(preview.items[0].path, "/Applications/Example Cask.app");
        assert_eq!(preview.items[0].size_bytes, Some(153_600_000));
        assert_eq!(preview.items[1].path,
                   "/var/folders/08/s979fjw972n3q9qhdbv35rtm0000gn/C/org.example.example-cask",
                   "the personal-data container keeps the CLI's spelling");
        assert_eq!(preview.items[1].size_bytes, Some(467_000));
        assert_eq!(preview.total_bytes, 154_067_000,
                   "the total sums the item lines, not the header's own size");
        assert!(preview.stdout_text.contains("Personal data to remove"),
                "the plan text is kept: {}", preview.stdout_text);
    }

    /// Both check marks are accepted, paths with spaces and Unicode survive,
    /// a `✔` line without a separator keeps an empty label, and the total
    /// sums only the understood sizes.
    #[test]
    fn preview_accepts_both_marks_and_unknown_sizes() {
        let text = "\
\u{1b}[2J\u{1b}[H◎ Matched 2 app(s):
◎ Mole GUI · 14.5MB
  ✓ /Users/example/Applications/Mole  GUI.app · 14.5MB
  ✔ ~/Library/Caches/org.example.mole-gui · --
  ✓ /Users/example/Папка A/Прочее · 1.12GB
  ✓ /no/separator/here
";
        let preview = parse_uninstall_preview(text).expect("the preview parses");

        assert_eq!(preview.app_name, "Mole GUI");
        assert_eq!(preview.matched_count, 1,
                   "the `◎ Matched 2 app(s):` line has no separator and does not count");
        assert_eq!(preview.items.len(), 4);
        assert_eq!(preview.items[0].path, "/Users/example/Applications/Mole  GUI.app",
                   "inner double spaces survive");
        assert_eq!(preview.items[0].size_bytes, Some(14_500_000));
        assert_eq!(preview.items[1].path, "~/Library/Caches/org.example.mole-gui");
        assert_eq!(preview.items[1].size_label, "--");
        assert_eq!(preview.items[1].size_bytes, None);
        assert_eq!(preview.items[2].path, "/Users/example/Папка A/Прочее");
        assert_eq!(preview.items[2].size_bytes, Some(1_120_000_000));
        assert_eq!(preview.items[3].path, "/no/separator/here");
        assert_eq!(preview.items[3].size_label, "");
        assert_eq!(preview.items[3].size_bytes, None);
        assert_eq!(preview.total_bytes, 14_500_000 + 1_120_000_000);
        assert!(!preview.stdout_text.contains('\u{1b}'));
    }

    /// Two real `◎ name · size` headers mean the name matched two
    /// applications: the count is two and the first header still names the
    /// preview. The `◎ Matched N app(s):` line does not count.
    #[test]
    fn preview_counts_every_real_header() {
        let text = "\
◎ Matched 2 app(s):
◎ First App · 10MB
  ✓ /Applications/First App.app · 10MB
◎ Second App · 20MB
  ✓ /Applications/Second App.app · 20MB
";
        let preview = parse_uninstall_preview(text).expect("the preview parses");

        assert_eq!(preview.matched_count, 2);
        assert_eq!(preview.app_name, "First App",
                   "the first header still names the preview");
        assert_eq!(preview.items.len(), 2);
        assert_eq!(preview.total_bytes, 30_000_000);
    }

    /// Empty preview output is a parse error, not an empty plan.
    #[test]
    fn preview_rejects_empty_output() {
        assert!(matches!(parse_uninstall_preview(""), Err(MoleError::Parse { .. })));
        assert!(matches!(parse_uninstall_preview("  \n "), Err(MoleError::Parse { .. })));
    }

    /// End to end through the scanner: the child receives `uninstall --list`
    /// as argv (no shell) and the ANSI-painted fixture JSON comes back typed.
    #[tokio::test]
    async fn scanner_list_passes_argv_and_parses() {
        let dir = scratch("argv-list");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let fixture_text = std::fs::read_to_string(fixture("apps.json")).expect("fixture");
        let script = write_script(
            &dir,
            "fake-mo",
            &format!(
                r#"[ "$1" = "uninstall" ] && [ "$2" = "--list" ] || exit 2
printf '%s %s' "$1" "$2" > "{argv}"
printf '\033[32m%s\033[0m\n' '{fixture}'"#,
                argv = argv_file,
                fixture = fixture_text.replace('\'', "'\\''")
            ),
        );

        let entries = AppsScanner::new()
            .list(script)
            .await
            .expect("the list succeeds");
        assert_eq!(fs_read(&argv_file), "uninstall --list");
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].name, "Mole Research Fixture");
        assert_eq!(entries[1].size_bytes, Some(153_600_000));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The preview scanner passes `uninstall --dry-run NAME` and parses the
    /// fixture plan.
    #[tokio::test]
    async fn scanner_preview_passes_argv_and_parses() {
        let dir = scratch("argv-preview");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &format!(
                r#"[ "$1" = "uninstall" ] && [ "$2" = "--dry-run" ] || exit 2
printf '%s %s %s' "$1" "$2" "$3" > "{argv}"
[ "$3" = "Mole Research Fixture" ] || exit 3
cat "{fixture}"
"#,
                argv = argv_file,
                fixture = fixture("apps-preview.stdout.txt").to_string_lossy()
            ),
        );

        let preview = AppsScanner::new()
            .preview(script, "Mole Research Fixture".to_owned())
            .await
            .expect("the preview succeeds");
        assert_eq!(fs_read(&argv_file), "uninstall --dry-run Mole Research Fixture");
        assert_eq!(preview.app_name, "Mole Research Fixture");
        assert_eq!(preview.matched_count, 1);
        assert_eq!(preview.items.len(), 2);
        assert_eq!(preview.total_bytes, 143_000);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A missing application is exit 1 with a warning on stdout: `Failed`
    /// carries that warning as its detail.
    #[tokio::test]
    async fn scanner_missing_app_reports_failed() {
        let dir = scratch("missing");
        let script = write_script(
            &dir,
            "missing-mo",
            r#"printf "Warning: No application found matching 'Mole GUI Missing 42efc556'\n"
exit 1"#,
        );
        match AppsScanner::new()
            .preview(script, "Mole GUI Missing 42efc556".to_owned())
            .await
        {
            Err(MoleError::Failed { status, detail }) => {
                assert!(status.contains('1'), "the exit status is kept: {status}");
                assert!(detail.contains("No application found matching"),
                        "the stdout warning feeds the detail: {detail}");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Broken JSON on a successful exit is a typed parse error through the
    /// bridge, and a non-zero exit prefers the stderr detail.
    #[tokio::test]
    async fn scanner_broken_json_and_stderr_detail() {
        let dir = scratch("broken");
        let script = write_script(&dir, "broken-mo", "printf 'not json\\n'");
        assert!(matches!(AppsScanner::new().list(script).await,
                         Err(MoleError::Parse { .. })));

        let stderr_script = write_script(
            &dir,
            "stderr-mo",
            r#"printf '\033[31muninstall failed\033[0m\n' >&2
exit 2"#,
        );
        match AppsScanner::new().list(stderr_script).await {
            Err(MoleError::Failed { detail, .. }) => {
                assert_eq!(detail, "uninstall failed", "ANSI-free stderr detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A missing absolute executable is a typed `NotFound` for both the
    /// catalog list and the preview: the spawn fails before any argument
    /// matters, and neither call panics nor hangs.
    #[tokio::test]
    async fn missing_executable_is_not_found() {
        let dir = scratch("missing-exec");
        let missing = dir.join("no-such-mo").to_string_lossy().into_owned();
        match AppsScanner::new().list(missing.clone()).await {
            Err(MoleError::NotFound) => {}
            other => panic!("expected NotFound, got {other:?}"),
        }
        match AppsScanner::new().preview(missing, "Any App".to_owned()).await {
            Err(MoleError::NotFound) => {}
            other => panic!("expected NotFound, got {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Cancelling kills the child: the list returns `Cancelled` and the
    /// process Mole would have spawned is gone.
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

        let scanner = AppsScanner::new();
        let task_scanner = scanner.clone();
        let task = tokio::spawn(async move { task_scanner.list(script).await });

        // Wait until the child has started and reported its PID.
        let pid = loop {
            if let Ok(text) = std::fs::read_to_string(&pid_file) {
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
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Input validation happens before anything launches.
    #[tokio::test]
    async fn scanner_validates_inputs() {
        let scanner = AppsScanner::new();
        assert!(matches!(scanner.list("relative/mo".to_owned()).await,
                         Err(MoleError::RelativePath)));
        assert!(matches!(scanner.preview("/bin/mo".to_owned(), String::new()).await,
                         Err(MoleError::InvalidPath { .. })));
        assert!(matches!(scanner.preview("/bin/mo".to_owned(), "   ".to_owned()).await,
                         Err(MoleError::InvalidPath { .. })));
        assert!(matches!(scanner.preview("relative/mo".to_owned(), "x".to_owned()).await,
                         Err(MoleError::RelativePath)));
    }

    /// The privileged Trash move validates before anything spawns: a
    /// relative path, `..`, `/` and the home itself are refused.
    #[tokio::test]
    async fn admin_trash_validates_paths() {
        let home = "/Users/tester";
        assert!(validate_admin_paths(&["/Users/tester/Library/x".to_owned()], home).is_ok());
        for bad in [
            "relative".to_owned(),
            "/a/../b".to_owned(),
            "/".to_owned(),
            String::new(),
            "/x/\n".to_owned(),
            home.to_owned(),
        ] {
            assert!(matches!(validate_admin_paths(&[bad.clone()], home),
                             Err(MoleError::InvalidPath { .. })),
                    "refused: {bad:?}");
        }
        assert!(matches!(admin_trash(vec!["/x".to_owned()], "relative".to_owned()).await,
                         Err(MoleError::InvalidPath { .. })));
    }

    fn fs_read(path: &str) -> String {
        std::fs::read_to_string(path).expect("read file")
    }
}