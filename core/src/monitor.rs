//! Live system monitoring from `mo status --watch`.
//!
//! Rust owns the Mole child process on a dedicated Tokio runtime: a background
//! task reads the NDJSON stream, tolerates nulls and bad lines, detects stalls
//! and reconnects, and stores the latest snapshot in shared state. Swift polls
//! that state through [`StatusMonitor::poll`], so the process lifecycle,
//! parsing and resilience stay in Rust while the UI stays responsive.

use std::{
    path::Path,
    process::Stdio,
    sync::{Arc, Mutex as StdMutex},
    time::{Duration, Instant},
};

use serde::Deserialize;
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, BufReader},
    process::{Child, Command},
    sync::mpsc,
    time::{sleep, timeout},
};

/// Homebrew and the system paths Mole needs to discover `brew` and tools.
const CHILD_PATH: &str = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
/// No NDJSON line for this long means the stream stalled and is restarted.
const MIN_STALL_SECS: u64 = 10;
/// Reconnect backoff after a stream ends; grows and is capped.
const MAX_BACKOFF_SECS: u64 = 16;
/// Keep the process list bounded for the UI.
const MAX_PROCESSES: usize = 30;

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// Connection lifecycle of the monitor stream, surfaced to the interface.
#[derive(uniffi::Enum, Clone, Debug)]
pub enum MonitorConnection {
    /// Not started yet.
    Idle,
    /// Launching or waiting for the first sample.
    Connecting,
    /// Receiving samples.
    Streaming,
    /// The stream ended or stalled; reconnecting. `detail` explains why.
    Reconnecting { detail: String },
    /// Stopped by the app.
    Stopped,
    /// Could not start or the executable is missing; `detail` explains why.
    Failed { detail: String },
}

/// One parsed `mo status` sample. Numeric fields fall back to zero and
/// unavailable sensors to `nil` so the first, partially null frame is safe.
#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct StatusSnapshot {
    pub collected_at: String,
    pub health_score: Option<i64>,
    pub health_message: Option<String>,
    pub process_count: i64,
    pub cpu: CpuSample,
    pub memory: MemorySample,
    pub disks: Vec<DiskSample>,
    pub disk_read_rate: f64,
    pub disk_write_rate: f64,
    pub network: Vec<NetworkSample>,
    pub battery: Option<BatterySample>,
    pub temperatures: Option<TemperatureSample>,
    pub top_processes: Vec<ProcessSample>,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct CpuSample {
    pub usage_percent: f64,
    pub load1: f64,
    pub load5: f64,
    pub load15: f64,
    pub core_count: i64,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct MemorySample {
    pub used_bytes: i64,
    pub total_bytes: i64,
    pub used_percent: f64,
    pub pressure: String,
    pub swap_used_bytes: i64,
    pub swap_total_bytes: i64,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct DiskSample {
    pub mount: String,
    pub used_bytes: i64,
    pub total_bytes: i64,
    pub used_percent: f64,
    pub is_external: bool,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct NetworkSample {
    pub name: String,
    pub rx_rate_mbs: f64,
    pub tx_rate_mbs: f64,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct BatterySample {
    pub percent: i64,
    pub status: String,
    pub time_left: Option<String>,
    pub health: Option<String>,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct TemperatureSample {
    /// `nil` when the sensor reports zero or is unavailable.
    pub cpu_temp: Option<f64>,
    pub gpu_temp: Option<f64>,
    pub battery_temp: Option<f64>,
    pub fan_speed: Option<i64>,
    pub fan_count: Option<i64>,
}

#[derive(uniffi::Record, Clone, Debug, Default)]
pub struct ProcessSample {
    pub pid: i64,
    pub name: String,
    pub cpu_percent: f64,
    pub memory_bytes: i64,
}

/// One poll of the monitor: the connection state plus the latest snapshot.
#[derive(uniffi::Record, Clone, Debug)]
pub struct MonitorUpdate {
    pub connection: MonitorConnection,
    pub snapshot: Option<StatusSnapshot>,
    /// Increments for every accepted snapshot so Swift can detect new samples.
    pub sequence: u64,
    /// The most recent stream or parse problem, for honest reporting.
    pub last_error: Option<String>,
}

// ---------------------------------------------------------------------------
// The monitor object
// ---------------------------------------------------------------------------

enum Control {
    Restart {
        executable: String,
        interval_seconds: u64,
    },
    Stop,
}

struct SharedState {
    connection: MonitorConnection,
    snapshot: Option<StatusSnapshot>,
    sequence: u64,
    last_error: Option<String>,
    /// PID of the live Mole child, or -1. Lets `kill_now` reap it synchronously
    /// on app quit without waiting for the async task.
    child_pid: i32,
}

struct Inner {
    control_tx: mpsc::UnboundedSender<Control>,
    state: Arc<StdMutex<SharedState>>,
}

/// App-lifetime monitor shared by the window and the menu bar.
#[derive(uniffi::Object)]
pub struct StatusMonitor {
    /// Owned so `drop` can shut it down cleanly; `None` after that.
    runtime: Option<tokio::runtime::Runtime>,
    inner: Arc<Inner>,
}

#[uniffi::export]
impl StatusMonitor {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .expect("could not start the monitor runtime");
        let state = Arc::new(StdMutex::new(SharedState {
            connection: MonitorConnection::Idle,
            snapshot: None,
            sequence: 0,
            last_error: None,
            child_pid: -1,
        }));
        let (control_tx, control_rx) = mpsc::unbounded_channel();
        let task_state = Arc::clone(&state);
        runtime.spawn(async move {
            monitor_task(control_rx, task_state).await;
        });
        Arc::new(Self {
            runtime: Some(runtime),
            inner: Arc::new(Inner { control_tx, state }),
        })
    }

    /// Start (or restart) the watch stream. Safe to call again, for example
    /// after the Mac wakes from sleep.
    pub fn start(&self, executable: String, interval_seconds: u64) {
        let interval_seconds = interval_seconds.clamp(1, 3600);
        // The state goes to `Connecting` before the command is sent: a stream
        // that fails to launch must never have its `Failed` state overwritten
        // by a later `Connecting` write from this call.
        set_connection(&self.inner.state, MonitorConnection::Connecting);
        let _ = self.inner.control_tx.send(Control::Restart {
            executable,
            interval_seconds,
        });
    }

    /// Stop the stream and kill the Mole child process.
    pub fn stop(&self) {
        let _ = self.inner.control_tx.send(Control::Stop);
    }

    /// Synchronously kill the live Mole child, if any. Used on app quit so the
    /// child is reaped before the process exits instead of being orphaned.
    /// This is a direct signal that does not wait for the async task.
    pub fn kill_now(&self) {
        let pid = self
            .inner
            .state
            .lock()
            .map(|state| state.child_pid)
            .unwrap_or(-1);
        if pid > 0 {
            // SIGKILL is immediate and uncatchable; `mo status --watch` is
            // stateless, so a hard kill cannot corrupt anything.
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGKILL);
            }
        }
    }

    /// Read the latest state. Cheap; the interface polls it on a short cadence.
    pub fn poll(&self) -> MonitorUpdate {
        let state = self
            .inner
            .state
            .lock()
            .expect("monitor state lock poisoned");
        MonitorUpdate {
            connection: state.connection.clone(),
            snapshot: state.snapshot.clone(),
            sequence: state.sequence,
            last_error: state.last_error.clone(),
        }
    }
}

impl Drop for StatusMonitor {
    fn drop(&mut self) {
        // Ask the task to stop, then shut the runtime down in the background so
        // it can kill and reap the Mole child. `kill_on_drop` on the child is
        // the guarantee if the task is dropped before it handles the stop.
        let _ = self.inner.control_tx.send(Control::Stop);
        if let Some(runtime) = self.runtime.take() {
            runtime.shutdown_background();
        }
    }
}

fn set_connection(state: &Arc<StdMutex<SharedState>>, connection: MonitorConnection) {
    if let Ok(mut guard) = state.lock() {
        guard.connection = connection;
    }
}

fn set_error(state: &Arc<StdMutex<SharedState>>, error: Option<String>) {
    if let Ok(mut guard) = state.lock() {
        guard.last_error = error;
    }
}

/// Record a terminal launch failure: surface both the message and the Failed
/// connection state so the interface can explain why monitoring is not running.
fn fail(state: &Arc<StdMutex<SharedState>>, detail: String) -> StreamOutcome {
    set_error(state, Some(detail.clone()));
    set_connection(state, MonitorConnection::Failed { detail });
    StreamOutcome::Failed
}

/// The background task: waits for stream commands, runs the child process and
/// reconnects with backoff when the stream ends or stalls.
async fn monitor_task(
    mut control_rx: mpsc::UnboundedReceiver<Control>,
    state: Arc<StdMutex<SharedState>>,
) {
    let mut config: Option<(String, u64)> = None;
    let mut backoff = 1u64;

    loop {
        // Wait for a stream to run. Without a config, block on a command.
        if config.is_none() {
            match control_rx.recv().await {
                Some(Control::Restart {
                    executable,
                    interval_seconds,
                }) => {
                    config = Some((executable, interval_seconds));
                    backoff = 1;
                }
                Some(Control::Stop) => {
                    set_connection(&state, MonitorConnection::Stopped);
                    return;
                }
                None => return,
            }
        }

        let (executable, interval_seconds) = config.clone().expect("config set above");
        set_connection(&state, MonitorConnection::Connecting);
        let outcome = run_stream(&executable, interval_seconds, &mut control_rx, &state).await;

        match outcome {
            StreamOutcome::Stopped => {
                set_connection(&state, MonitorConnection::Stopped);
                return;
            }
            StreamOutcome::Restarted {
                executable,
                interval_seconds,
            } => {
                config = Some((executable, interval_seconds));
                backoff = 1;
            }
            StreamOutcome::Failed => {
                // The run_stream already recorded the failure and set the
                // Failed state; wait for a fresh start instead of retrying.
                config = None;
            }
            StreamOutcome::Ended { reason } => {
                set_error(&state, Some(reason.clone()));
                set_connection(&state, MonitorConnection::Reconnecting { detail: reason });
                // Wait out the backoff, but stay responsive to Stop/Restart.
                match tokio::select! {
                    _ = sleep(Duration::from_secs(backoff)) => None,
                    command = control_rx.recv() => command,
                } {
                    Some(Control::Restart {
                        executable,
                        interval_seconds,
                    }) => {
                        config = Some((executable, interval_seconds));
                        backoff = 1;
                    }
                    Some(Control::Stop) => {
                        set_connection(&state, MonitorConnection::Stopped);
                        return;
                    }
                    // Backoff elapsed with no command: keep the same config so
                    // the loop reconnects automatically.
                    None => {}
                }
                backoff = (backoff * 2).min(MAX_BACKOFF_SECS);
            }
        }
    }
}

enum StreamOutcome {
    Stopped,
    Restarted {
        executable: String,
        interval_seconds: u64,
    },
    /// The stream could not run (bad path or missing executable); the state is
    /// already set to Failed and the task waits for a fresh start.
    Failed,
    Ended {
        reason: String,
    },
}

/// Run one child-process lifetime, reading NDJSON lines until it ends.
async fn run_stream(
    executable: &str,
    interval_seconds: u64,
    control_rx: &mut mpsc::UnboundedReceiver<Control>,
    state: &Arc<StdMutex<SharedState>>,
) -> StreamOutcome {
    if !Path::new(executable).is_absolute() {
        return fail(state, "The Mole path must be absolute".to_owned());
    }

    let interval = format!("{interval_seconds}s");
    let mut child = match Command::new(executable)
        .args([
            "status",
            "--watch",
            "--interval",
            &interval,
            "--proc-cpu-alerts=false",
        ])
        .env("PATH", CHILD_PATH)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(child) => child,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return fail(state, "The Mole executable was not found".to_owned());
        }
        Err(error) => {
            return fail(state, format!("Could not launch Mole: {error}"));
        }
    };

    // Record the live PID so `kill_now` can reap it synchronously on quit.
    if let Ok(mut guard) = state.lock() {
        guard.child_pid = child.id().map(|id| id as i32).unwrap_or(-1);
    }

    let Some(stdout) = child.stdout.take() else {
        let reason = "Mole produced no status stream".to_owned();
        terminate(child, state).await;
        return StreamOutcome::Ended { reason };
    };
    // Drain stderr concurrently into a bounded byte buffer so a chatty Mole
    // cannot fill the pipe and block. Diagnostics read it after the child ends.
    let mut stderr_drain = child.stderr.take().map(|mut stderr| {
        tokio::spawn(async move {
            let mut bytes: Vec<u8> = Vec::new();
            let mut chunk = [0u8; 512];
            loop {
                match stderr.read(&mut chunk).await {
                    Ok(0) | Err(_) => break,
                    Ok(read) => {
                        bytes.extend_from_slice(&chunk[..read]);
                        // Byte-level ring: keeps the most recent ~8KB without
                        // ever slicing a UTF-8 string mid-character.
                        if bytes.len() > 8192 {
                            let excess = bytes.len() - 4096;
                            bytes.drain(..excess);
                        }
                    }
                }
            }
            bytes
        })
    });

    let mut reader = BufReader::new(stdout);
    let stall = Duration::from_secs((interval_seconds * 3).max(MIN_STALL_SECS));
    // Also the budget for "lines arrive but none is a valid frame".
    let invalid_limit = stall;
    let stream_start = Instant::now();
    let mut last_valid: Option<Instant> = None;
    let mut line = String::new();

    loop {
        line.clear();
        let read = tokio::select! {
            result = timeout(stall, reader.read_line(&mut line)) => Read::Line(result),
            command = control_rx.recv() => Read::Control(command),
        };

        match read {
            Read::Control(Some(Control::Stop)) => {
                terminate(child, state).await;
                return StreamOutcome::Stopped;
            }
            Read::Control(Some(Control::Restart {
                executable,
                interval_seconds,
            })) => {
                terminate(child, state).await;
                return StreamOutcome::Restarted {
                    executable,
                    interval_seconds,
                };
            }
            Read::Control(None) => {
                terminate(child, state).await;
                return StreamOutcome::Stopped;
            }
            Read::Line(Ok(Ok(0))) => {
                // stdout hit EOF. The child may still be alive (it closed
                // stdout), so reap it with a bound instead of waiting forever.
                let status = terminate(child, state).await;
                let text = drain_stderr(stderr_drain.take()).await;
                return StreamOutcome::Ended {
                    reason: diagnostic(status, &text),
                };
            }
            Read::Line(Ok(Ok(_))) => {
                match parse_status_line(&line) {
                    Ok(snapshot) => {
                        last_valid = Some(Instant::now());
                        if let Ok(mut guard) = state.lock() {
                            guard.snapshot = Some(snapshot);
                            guard.sequence += 1;
                            guard.connection = MonitorConnection::Streaming;
                            guard.last_error = None;
                        }
                    }
                    Err(error) => {
                        // A single malformed line must not drop the stream.
                        set_error(state, Some(format!("Skipped a bad status line: {error}")));
                    }
                }
                // Continuous output that is never valid would reset the
                // per-line stall timeout forever; bound the gap since the last
                // valid frame instead so the stream reconnects.
                let since_valid = last_valid
                    .map(|valid| valid.elapsed())
                    .unwrap_or_else(|| stream_start.elapsed());
                if since_valid > invalid_limit {
                    terminate(child, state).await;
                    let text = drain_stderr(stderr_drain.take()).await;
                    return StreamOutcome::Ended {
                        reason: format!(
                            "No valid status frame for {}s{}",
                            since_valid.as_secs(),
                            hint(&text)
                        ),
                    };
                }
            }
            Read::Line(Ok(Err(error))) => {
                terminate(child, state).await;
                let text = drain_stderr(stderr_drain.take()).await;
                return StreamOutcome::Ended {
                    reason: format!("Status stream read error: {error}{}", hint(&text)),
                };
            }
            Read::Line(Err(_elapsed)) => {
                terminate(child, state).await;
                let text = drain_stderr(stderr_drain.take()).await;
                return StreamOutcome::Ended {
                    reason: format!(
                        "Status stream stalled for {}s{}",
                        stall.as_secs(),
                        hint(&text)
                    ),
                };
            }
        }
    }
}

enum Read {
    Line(Result<Result<usize, std::io::Error>, tokio::time::error::Elapsed>),
    Control(Option<Control>),
}

/// Reap the child without hanging: check `try_wait` first, and only if it is
/// still running (for example stdout closed while the process lives) kill it
/// and bound the wait. Clears the recorded PID so `kill_now` can never signal
/// a recycled PID after the child is gone.
async fn terminate(
    mut child: Child,
    state: &Arc<StdMutex<SharedState>>,
) -> Option<std::process::ExitStatus> {
    let status = match child.try_wait() {
        Ok(Some(status)) => Some(status),
        Ok(None) => {
            let _ = child.kill().await;
            match timeout(Duration::from_secs(2), child.wait()).await {
                Ok(Ok(status)) => Some(status),
                _ => None,
            }
        }
        Err(_) => None,
    };
    if let Ok(mut guard) = state.lock() {
        guard.child_pid = -1;
    }
    status
}

/// Await the concurrent stderr drain task and turn the captured bytes into a
/// trimmed string. The buffer is already bounded byte-wise and the lossy
/// conversion here never splits a UTF-8 character.
async fn drain_stderr(handle: Option<tokio::task::JoinHandle<Vec<u8>>>) -> String {
    match handle {
        Some(handle) => handle
            .await
            .map(|bytes| String::from_utf8_lossy(&bytes).trim().to_owned())
            .unwrap_or_default(),
        None => String::new(),
    }
}

fn hint(text: &str) -> String {
    if text.is_empty() {
        String::new()
    } else {
        format!(": {text}")
    }
}

fn diagnostic(status: Option<std::process::ExitStatus>, stderr: &str) -> String {
    let status = status
        .map(|status| status.to_string())
        .unwrap_or_else(|| "no exit status".to_owned());
    format!("Status stream ended ({status}){}", hint(stderr))
}

// ---------------------------------------------------------------------------
// NDJSON parsing (null-tolerant)
// ---------------------------------------------------------------------------

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawStatus {
    collected_at: Option<String>,
    health_score: Option<i64>,
    health_score_msg: Option<String>,
    procs: Option<i64>,
    cpu: Option<RawCpu>,
    memory: Option<RawMemory>,
    disks: Option<Vec<RawDisk>>,
    disk_io: Option<RawDiskIo>,
    network: Option<Vec<RawNetwork>>,
    batteries: Option<Vec<RawBattery>>,
    thermal: Option<RawThermal>,
    top_processes: Option<Vec<RawProcess>>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawCpu {
    usage: Option<f64>,
    load1: Option<f64>,
    load5: Option<f64>,
    load15: Option<f64>,
    core_count: Option<i64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawMemory {
    used: Option<i64>,
    total: Option<i64>,
    used_percent: Option<f64>,
    pressure: Option<String>,
    swap_used: Option<i64>,
    swap_total: Option<i64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawDisk {
    mount: Option<String>,
    used: Option<i64>,
    total: Option<i64>,
    used_percent: Option<f64>,
    external: Option<bool>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawDiskIo {
    read_rate: Option<f64>,
    write_rate: Option<f64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawNetwork {
    name: Option<String>,
    rx_rate_mbs: Option<f64>,
    tx_rate_mbs: Option<f64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawBattery {
    percent: Option<i64>,
    status: Option<String>,
    time_left: Option<String>,
    health: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawThermal {
    cpu_temp: Option<f64>,
    gpu_temp: Option<f64>,
    battery_temp: Option<f64>,
    fan_speed: Option<i64>,
    fan_count: Option<i64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct RawProcess {
    pid: Option<i64>,
    name: Option<String>,
    cpu: Option<f64>,
    memory_bytes: Option<i64>,
}

/// Parse one NDJSON line into a snapshot. Unknown fields are ignored, nulls and
/// missing sections fall back to empty/zero, and a non-object or invalid JSON
/// line is an error the caller skips.
pub fn parse_status_line(line: &str) -> Result<StatusSnapshot, String> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return Err("empty line".to_owned());
    }
    let raw: RawStatus = serde_json::from_str(trimmed).map_err(|error| error.to_string())?;
    Ok(convert(raw))
}

fn convert(raw: RawStatus) -> StatusSnapshot {
    let cpu = raw.cpu.unwrap_or_default();
    let memory = raw.memory.unwrap_or_default();
    let disks = raw
        .disks
        .unwrap_or_default()
        .into_iter()
        .map(|disk| DiskSample {
            mount: disk.mount.unwrap_or_default(),
            used_bytes: disk.used.unwrap_or(0),
            total_bytes: disk.total.unwrap_or(0),
            used_percent: disk.used_percent.unwrap_or(0.0),
            is_external: disk.external.unwrap_or(false),
        })
        .collect();
    let disk_io = raw.disk_io.unwrap_or_default();
    let network = raw
        .network
        .unwrap_or_default()
        .into_iter()
        .map(|net| NetworkSample {
            name: net.name.unwrap_or_default(),
            rx_rate_mbs: net.rx_rate_mbs.unwrap_or(0.0),
            tx_rate_mbs: net.tx_rate_mbs.unwrap_or(0.0),
        })
        .collect();
    let battery = raw
        .batteries
        .unwrap_or_default()
        .into_iter()
        .next()
        .map(|battery| BatterySample {
            percent: battery.percent.unwrap_or(0),
            status: battery.status.unwrap_or_default(),
            time_left: battery.time_left.filter(|value| !value.is_empty()),
            health: battery.health.filter(|value| !value.is_empty()),
        });
    let temperatures = raw.thermal.map(|thermal| TemperatureSample {
        cpu_temp: positive(thermal.cpu_temp),
        gpu_temp: positive(thermal.gpu_temp),
        battery_temp: positive(thermal.battery_temp),
        fan_speed: thermal
            .fan_count
            .filter(|count| *count > 0)
            .and(thermal.fan_speed),
        fan_count: thermal.fan_count,
    });
    let top_processes = raw
        .top_processes
        .unwrap_or_default()
        .into_iter()
        .take(MAX_PROCESSES)
        .map(|process| ProcessSample {
            pid: process.pid.unwrap_or(0),
            name: process.name.unwrap_or_default(),
            cpu_percent: process.cpu.unwrap_or(0.0),
            memory_bytes: process.memory_bytes.unwrap_or(0),
        })
        .collect();

    StatusSnapshot {
        collected_at: raw.collected_at.unwrap_or_default(),
        health_score: raw.health_score,
        health_message: raw.health_score_msg,
        process_count: raw.procs.unwrap_or(0),
        cpu: CpuSample {
            usage_percent: cpu.usage.unwrap_or(0.0),
            load1: cpu.load1.unwrap_or(0.0),
            load5: cpu.load5.unwrap_or(0.0),
            load15: cpu.load15.unwrap_or(0.0),
            core_count: cpu.core_count.unwrap_or(0),
        },
        memory: MemorySample {
            used_bytes: memory.used.unwrap_or(0),
            total_bytes: memory.total.unwrap_or(0),
            used_percent: memory.used_percent.unwrap_or(0.0),
            pressure: memory.pressure.unwrap_or_default(),
            swap_used_bytes: memory.swap_used.unwrap_or(0),
            swap_total_bytes: memory.swap_total.unwrap_or(0),
        },
        disks,
        disk_read_rate: disk_io.read_rate.unwrap_or(0.0),
        disk_write_rate: disk_io.write_rate.unwrap_or(0.0),
        network,
        battery,
        temperatures,
        top_processes,
    }
}

/// Temperatures of zero mean "unavailable" on Apple Silicon; report them as nil.
fn positive(value: Option<f64>) -> Option<f64> {
    value.filter(|value| *value > 0.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The first `--watch` frame carries nulls for battery/processes and empty
    /// hardware; it must parse into a safe, mostly-empty snapshot.
    #[test]
    fn parses_first_frame_with_nulls() {
        let line = r#"{"collected_at":"2026-12-21T21:21:04+02:00","host":"Mac","procs":659,
            "health_score":81,"health_score_msg":"Good","cpu":{"usage":23.9,"load1":4.0,"core_count":8},
            "gpu":null,"memory":{"used":7264911360,"total":8589934592,"used_percent":84.5,"pressure":"","swap_used":5344002048,"swap_total":6442450944},
            "disks":[{"mount":"/","used":221918597120,"total":245107195904,"used_percent":90.5,"external":false}],
            "disk_io":{"read_rate":0,"write_rate":0},"network":[{"name":"en0","rx_rate_mbs":0.02,"tx_rate_mbs":0.01}],
            "batteries":null,"thermal":null,"top_processes":null,"sensors":null}"#;
        let snapshot = parse_status_line(line).expect("first frame must parse");
        assert_eq!(snapshot.process_count, 659);
        assert_eq!(snapshot.cpu.usage_percent, 23.9);
        assert_eq!(snapshot.cpu.core_count, 8);
        assert_eq!(snapshot.memory.swap_total_bytes, 6_442_450_944);
        assert_eq!(snapshot.disks.len(), 1);
        assert_eq!(snapshot.disks[0].mount, "/");
        assert_eq!(snapshot.network.len(), 1);
        assert!(snapshot.battery.is_none());
        assert!(snapshot.temperatures.is_none());
        assert!(snapshot.top_processes.is_empty());
    }

    /// A full frame fills battery, temperatures and processes; zero temps are
    /// reported as unavailable.
    #[test]
    fn parses_full_frame_and_drops_zero_temps() {
        let line = r#"{"collected_at":"2026-12-21T20:32:26+02:00","procs":786,"health_score":54,
            "cpu":{"usage":87.9,"load1":2.4,"load5":2.6,"load15":4.0,"core_count":8},
            "memory":{"used":7309295616,"total":8589934592,"used_percent":85.1,"pressure":"warn","swap_used":5140840448,"swap_total":6442450944},
            "disks":[{"mount":"/","used":218124550144,"total":245107195904,"used_percent":89.0,"external":false}],
            "batteries":[{"percent":93,"status":"charging","time_left":"0:28","health":"Good","cycle_count":649}],
            "thermal":{"cpu_temp":0,"gpu_temp":0,"battery_temp":33.29,"fan_speed":0,"fan_count":0},
            "top_processes":[{"pid":123,"name":"example","cpu":30.2,"memory_bytes":365035520}]}"#;
        let snapshot = parse_status_line(line).expect("full frame must parse");
        assert_eq!(snapshot.battery.as_ref().map(|b| b.percent), Some(93));
        assert_eq!(
            snapshot
                .battery
                .as_ref()
                .and_then(|b| b.time_left.as_deref()),
            Some("0:28")
        );
        let thermal = snapshot.temperatures.expect("thermal present");
        assert_eq!(thermal.cpu_temp, None);
        assert_eq!(thermal.gpu_temp, None);
        assert_eq!(thermal.battery_temp, Some(33.29));
        assert_eq!(snapshot.top_processes.len(), 1);
        assert_eq!(snapshot.top_processes[0].name, "example");
        assert_eq!(snapshot.memory.pressure, "warn");
    }

    /// Unknown fields are ignored and a missing whole section is safe.
    #[test]
    fn ignores_unknown_fields_and_missing_sections() {
        let line = r#"{"collected_at":"now","some_future_field":{"nested":[1,2,3]},
            "cpu":{"usage":10.0,"brand_new":true}}"#;
        let snapshot = parse_status_line(line).expect("sparse frame must parse");
        assert_eq!(snapshot.cpu.usage_percent, 10.0);
        assert_eq!(snapshot.process_count, 0);
        assert!(snapshot.disks.is_empty());
        assert!(snapshot.battery.is_none());
    }

    /// Invalid JSON and empty lines are errors the stream loop skips.
    #[test]
    fn rejects_invalid_lines() {
        assert!(parse_status_line("").is_err());
        assert!(parse_status_line("   ").is_err());
        assert!(parse_status_line("not json").is_err());
        assert!(parse_status_line("[1,2,3]").is_err());
    }

    /// A missing absolute executable fails the monitor into the typed
    /// `Failed` connection state carrying the explanatory detail: `poll`
    /// reports it, the snapshot stays empty and a waiting consumer sees the
    /// failure instead of a hang.
    #[test]
    fn missing_executable_reports_failed() {
        let monitor = StatusMonitor::new();
        monitor.start("/nonexistent/mole-status-mo".to_owned(), 2);

        // The stream task runs on the monitor's own runtime; wait for the
        // failure with a deadline so a regression surfaces as a timeout
        // rather than a hang.
        let deadline = Instant::now() + Duration::from_secs(10);
        let update = loop {
            let update = monitor.poll();
            if matches!(update.connection, MonitorConnection::Failed { .. }) {
                break update;
            }
            assert!(Instant::now() < deadline,
                    "the monitor never reported the missing executable");
            std::thread::sleep(Duration::from_millis(20));
        };
        match &update.connection {
            MonitorConnection::Failed { detail } => {
                assert_eq!(detail, "The Mole executable was not found");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        assert_eq!(update.last_error.as_deref(),
                   Some("The Mole executable was not found"));
        assert!(update.snapshot.is_none());
        assert_eq!(update.sequence, 0);
    }
}
