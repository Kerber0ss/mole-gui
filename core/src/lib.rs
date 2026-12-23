use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use tokio::{process::Command, sync::watch, time::timeout};

uniffi::setup_scaffolding!();

pub mod analyze;
pub mod apps;
pub mod clean;
pub mod history;
pub mod monitor;
pub mod optimize;
pub mod sudo;

/// Homebrew and the system paths the Mole children receive. Shared by the
/// clean scan, the apps invocations and the history export; the analyze
/// module keeps its own copy.
pub(crate) const CHILD_PATH: &str =
    "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";

/// A failed child launch: a missing executable is `NotFound`, anything else
/// carries the IO detail.
pub(crate) fn launch_error(error: std::io::Error) -> MoleError {
    if error.kind() == std::io::ErrorKind::NotFound {
        MoleError::NotFound
    } else {
        MoleError::Launch {
            detail: error.to_string(),
        }
    }
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum MoleError {
    #[error("Expected an absolute path to Mole")]
    RelativePath,
    #[error("Mole executable was not found")]
    NotFound,
    #[error("Could not launch Mole: {detail}")]
    Launch { detail: String },
    #[error("Mole version check was cancelled")]
    Cancelled,
    #[error("Mole version check timed out")]
    TimedOut,
    #[error("Mole exited with status {status}: {detail}")]
    Failed { status: String, detail: String },
    #[error("Mole did not return a version")]
    MissingVersion,
    #[error("Invalid path: {detail}")]
    InvalidPath { detail: String },
    #[error("Mole returned unreadable analyze output: {detail}")]
    Parse { detail: String },
    #[error("Local storage failed: {detail}")]
    Storage { detail: String },
    /// The real `mo clean` apply is blocked by the dev gate (PLAN.md 06.1):
    /// the `destructive-clean` feature is off, or the `MOLE_GUI_CLEAN_APPLY`
    /// env token (and for the Homebrew Mole paths `MOLE_GUI_ALLOW_REAL_MOLE`)
    /// is missing. Nothing is spawned and no sudo dialog is shown.
    #[error("Real Mole apply is disabled: build with the destructive-clean feature and set MOLE_GUI_CLEAN_APPLY (plus MOLE_GUI_ALLOW_REAL_MOLE for /opt/homebrew/bin/mo and /usr/local/bin/mo)")]
    ApplyDisabled,
    /// The apply arrived with a preview token this scanner did not issue (or
    /// already spent): a fresh `mo clean --dry-run` preview is required first.
    #[error("The clean preview is stale; run a fresh preview before applying")]
    StalePreview,
    /// One `exclusions` entry of a clean apply is not part of the confirmed
    /// preview: it is neither one of the preview's item paths nor located
    /// under one. The apply refuses it before the token is spent and before
    /// anything spawns. A dedicated variant (chosen over a plain
    /// `InvalidPath`) lets the interface tell «the selection left the
    /// preview» from «the path is malformed».
    #[error("The exclusion is not part of the current clean preview: {path}")]
    ExclusionNotInPreview { path: String },
}

#[derive(uniffi::Object)]
pub struct MoleVersionCheck {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl MoleVersionCheck {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    pub async fn run(&self, executable: String) -> Result<String, MoleError> {
        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            result = read_version(executable) => result,
        }
    }
}

async fn read_version(executable: String) -> Result<String, MoleError> {
    if !Path::new(&executable).is_absolute() {
        return Err(MoleError::RelativePath);
    }

    let mut command = Command::new(executable);
    command
        .arg("--version")
        .env("PATH", "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let output = timeout(Duration::from_secs(10), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                MoleError::NotFound
            } else {
                MoleError::Launch {
                    detail: error.to_string(),
                }
            }
        })?;

    if !output.status.success() {
        return Err(MoleError::Failed {
            status: output.status.to_string(),
            detail: String::from_utf8_lossy(&output.stderr).trim().to_owned(),
        });
    }

    String::from_utf8_lossy(&output.stdout)
        .lines()
        .find_map(|line| line.strip_prefix("Mole version "))
        .filter(|version| !version.trim().is_empty())
        .map(|version| version.trim().to_owned())
        .ok_or(MoleError::MissingVersion)
}

/// Minimal menu quick scan: run `mo clean --dry-run` and capture its text.
///
/// This is preview-only. It never applies anything and does not read Mole's
/// `clean-list.txt` export; the interface states that the dry run may refresh
/// that export as a side effect. The child runs with an argv array (no shell),
/// a controlled PATH, `kill_on_drop`, and a timeout so a slow scan cannot hang
/// the menu.
///
/// The free function has no cancellation handle; the menu uses
/// [`QuickScanRunner`], which cancels the running child.
#[uniffi::export(async_runtime = "tokio")]
pub async fn clean_preview(executable: String) -> Result<String, MoleError> {
    if !Path::new(&executable).is_absolute() {
        return Err(MoleError::RelativePath);
    }
    run_clean_preview(&executable).await
}

/// The menu quick scan as a cancellable object: the same captured text as
/// [`clean_preview`], with `cancel()` killing the child the moment the scan
/// future is dropped (`kill_on_drop`). Each run gets its own runner, so
/// cancelling one never poisons the next.
#[derive(uniffi::Object)]
pub struct QuickScanRunner {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl QuickScanRunner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    /// Cancel the running scan. The child is killed and `run` returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Run the captured `mo clean --dry-run` preview.
    pub async fn run(&self, executable: String) -> Result<String, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the scan future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_clean_preview(&executable) => result,
        }
    }
}

/// The child-process half of [`clean_preview`] and [`QuickScanRunner::run`].
async fn run_clean_preview(executable: &str) -> Result<String, MoleError> {
    let mut command = Command::new(executable);
    command
        .args(["clean", "--dry-run"])
        .env(
            "PATH",
            "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        )
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let output = timeout(Duration::from_secs(90), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(|error| {
            if error.kind() == std::io::ErrorKind::NotFound {
                MoleError::NotFound
            } else {
                MoleError::Launch {
                    detail: error.to_string(),
                }
            }
        })?;

    if !output.status.success() {
        return Err(MoleError::Failed {
            status: output.status.to_string(),
            detail: strip_ansi(&String::from_utf8_lossy(&output.stderr))
                .trim()
                .to_owned(),
        });
    }

    Ok(strip_ansi(&String::from_utf8_lossy(&output.stdout)))
}

/// Remove ANSI escape sequences (CSI and OSC) so captured CLI text renders as
/// plain text. Lone escapes are dropped; this targets the preview display only.
pub(crate) fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\u{1b}' {
            out.push(c);
            continue;
        }
        match chars.peek() {
            // CSI: ESC [ … final byte in 0x40–0x7E.
            Some(&'[') => {
                chars.next();
                while let Some(b) = chars.next() {
                    if ('@'..='~').contains(&b) {
                        break;
                    }
                }
            }
            // OSC / string sequence: ESC ] … BEL or ESC.
            Some(&']') => {
                chars.next();
                while let Some(b) = chars.next() {
                    if b == '\u{7}' || b == '\u{1b}' {
                        break;
                    }
                }
            }
            // Simple two-character escape.
            Some(_) => {
                chars.next();
            }
            None => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::strip_ansi;

    #[test]
    fn strips_csi_and_osc_sequences() {
        assert_eq!(strip_ansi("\u{1b}[31mred\u{1b}[0m"), "red");
        assert_eq!(strip_ansi("a\u{1b}]0;title\u{7}b"), "ab");
        assert_eq!(strip_ansi("plain\ntext"), "plain\ntext");
        assert_eq!(strip_ansi("\u{1b}[1;2H\u{1b}[2Jok"), "ok");
    }
}
