use std::{path::Path, process::Stdio, sync::Arc, time::Duration};

use tokio::{process::Command, sync::watch, time::timeout};

uniffi::setup_scaffolding!();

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
