//! A `mo` session of its own: one pty that carries both the sudo
//! authentication and the command (PLAN.md 06.1).
//!
//! The sudo ticket lives in the pty *session*, not on the tty name: `sudo -v`
//! on a pty raises the system dialog and the ticket, but `sudo -n -v` from a
//! different session on the same tty fails (the 2026-12-23 spike,
//! `build/sudo-spike*.c`). So authorization and `mo clean` run as one process
//! tree inside one `forkpty` session: the child is `/bin/sh -c
//! 'sudo -v >/dev/null && exec "$0" "$@" </dev/null'`, where `$0` is the Mole
//! executable and `$@` its arguments. `exec` keeps the session, the pid and
//! the ppid; Mole's stdin is `/dev/null` (the CLI then takes its non-TTY code
//! path and adopts the session instead of prompting), while its stdout and
//! stderr are the pty, so the PAM dialog and the CLI report both reach the
//! parent through the master side.
//!
//! The password never passes through this code: the GUI writes nothing into
//! the pty, it only drains the master. Authentication is the system dialog
//! (Touch ID via `pam_tid` or the password), exactly as in a terminal.
//!
//! The parent drains the master non-blockingly (`poll`), cleans the text with
//! [`crate::strip_ansi`] and drops the spinner frames Mole paints on a tty
//! (`\r`-joined `⠖`-family braille frames with their messages). Cancellation
//! and timeout stop the whole process group — the `forkpty` child is the
//! session leader, so `kill(-pid)` reaches every process Mole spawned:
//! SIGTERM first, SIGKILL after a two-second grace.

use std::{
    ffi::CString,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

use tokio::sync::watch;

use crate::{MoleError, CHILD_PATH};

/// A live progress callback of a pty session: every complete line or
/// carriage-return segment the session writes, ANSI-free and trimmed. The
/// session never blocks on it.
pub(crate) type PtyProgress = Arc<dyn Fn(&str) + Send + Sync>;

/// The wrapper the pty child runs. `sudo -v` authenticates inside this
/// session (the dialog is raised by PAM; nothing is written into the pty),
/// and `exec "$0" "$@"` replaces the shell with Mole while keeping the
/// session — so the ticket is visible to the command. Mole's stdin becomes
/// `/dev/null`: the CLI takes its non-interactive path and adopts the session
/// instead of prompting. The script is a constant; every user-provided string
/// travels as an argv element (`$0`, `$@`), never interpolated into it.
pub(crate) const SUDO_WRAPPER_SCRIPT: &str =
    "sudo -v >/dev/null && exec \"$0\" \"$@\" </dev/null";

/// The grace period between SIGTERM and SIGKILL when stopping a session.
const KILL_GRACE: Duration = Duration::from_secs(2);

/// The Mole argv of a sudo session: `/bin/sh` runs the wrapper script with
/// the Mole path as `$0` and the Mole arguments as `$@`.
pub(crate) fn sudo_session_argv(mo_path: &str, args: &[String]) -> Vec<String> {
    let mut argv = vec![
        "sh".to_owned(),
        "-c".to_owned(),
        SUDO_WRAPPER_SCRIPT.to_owned(),
        mo_path.to_owned(),
    ];
    argv.extend_from_slice(args);
    argv
}

/// The `PATH` of a sudo session: the controlled [`CHILD_PATH`] the other
/// children receive. For the stub-pty checks only, `MOLE_GUI_SESSION_PATH`
/// is prepended, so a test can shadow `sudo` with a stub and still reach the
/// standard tools; the app never sets that variable.
fn session_path() -> String {
    match std::env::var("MOLE_GUI_SESSION_PATH") {
        Ok(value) if !value.trim().is_empty() => format!("{value}:{CHILD_PATH}"),
        _ => CHILD_PATH.to_owned(),
    }
}

/// The environment of a sudo session: the explicit `HOME`, the `USER`
/// fallback chain of [`crate::optimize::child_user`] (also exported as
/// `LOGNAME`, which sudo and the shell scripts read), a terminal type so the
/// CLI's terminal detection behaves like a real session, and the controlled
/// `PATH` every other child receives.
pub(crate) fn sudo_session_env(home: &str) -> Vec<(String, String)> {
    let user = crate::optimize::child_user(
        std::env::var("USER").ok(),
        std::env::var("LOGNAME").ok(),
        home,
    );
    vec![
        ("HOME".to_owned(), home.to_owned()),
        ("USER".to_owned(), user.clone()),
        ("LOGNAME".to_owned(), user),
        ("TERM".to_owned(), "xterm-256color".to_owned()),
        ("PATH".to_owned(), session_path()),
    ]
}

/// One blocking pty session: the argv executed by `/bin/sh` (or any other
/// program — the tests run harmless scripts through the same mechanism), the
/// environment it receives and the timeout bound.
pub(crate) struct PtySession {
    pub argv: Vec<String>,
    pub env: Vec<(String, String)>,
    pub timeout: Duration,
}

/// What a finished pty session produced. `text` is the merged stdout+stderr
/// of the session (a pty cannot tell them apart) after ANSI cleanup and
/// spinner filtering. `exit_code` is the child's exit code, `128 + signal`
/// when it was killed by a signal, `-1` when it could not be reaped.
pub(crate) struct PtyOutcome {
    pub text: String,
    pub exit_code: i32,
    pub timed_out: bool,
    pub cancelled: bool,
}

/// The braille frames Mole 1.77.0 animates its spinner with (`mo_spinner_chars`).
const SPINNER_FRAMES: [char; 4] = ['\u{2816}', '\u{2832}', '\u{2834}', '\u{2826}'];

// ---------------------------------------------------------------------------
// Blocking session
// ---------------------------------------------------------------------------

/// Run one pty session to completion (blocking; the caller owns the thread).
///
/// `cancel` is polled while draining: once it is set, the whole process group
/// receives SIGTERM and, two seconds later, SIGKILL. The same happens when
/// `session.timeout` elapses. The master is drained until the child is reaped,
/// so the last words of a cancelled run still arrive.
pub(crate) fn run_pty_session(
    session: &PtySession,
    cancel: &AtomicBool,
) -> Result<PtyOutcome, MoleError> {
    run_pty_session_observed(session, cancel, None)
}

/// The session with a live line observer: `progress` receives every complete
/// segment as it arrives (the spinner's `Cleaning … i/n` labels become a real
/// progress feed), while the returned outcome still carries the whole text.
pub(crate) fn run_pty_session_observed(
    session: &PtySession,
    cancel: &AtomicBool,
    progress: Option<&PtyProgress>,
) -> Result<PtyOutcome, MoleError> {
    // The C strings and the pointer arrays are built before the fork:
    // between fork and execve the child must not allocate (the parent is
    // multi-threaded, the heap may be mid-mutation).
    let argv: Vec<CString> = session
        .argv
        .iter()
        .map(|arg| CString::new(arg.as_str()).unwrap_or_default())
        .collect();
    let envp: Vec<CString> = session
        .env
        .iter()
        .map(|(key, value)| CString::new(format!("{key}={value}")).unwrap_or_default())
        .collect();
    let mut argv_ptrs: Vec<*const libc::c_char> =
        argv.iter().map(|arg| arg.as_ptr()).collect();
    argv_ptrs.push(std::ptr::null());
    let mut envp_ptrs: Vec<*const libc::c_char> =
        envp.iter().map(|entry| entry.as_ptr()).collect();
    envp_ptrs.push(std::ptr::null());

    let mut master: libc::c_int = 0;
    let mut winsize = libc::winsize {
        ws_row: 24,
        ws_col: 80,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let pid = unsafe {
        libc::forkpty(
            &mut master,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut winsize,
        )
    };
    if pid < 0 {
        return Err(MoleError::Launch {
            detail: format!("forkpty: {}", std::io::Error::last_os_error()),
        });
    }

    if pid == 0 {
        // The child: a new session with the pty as controlling terminal.
        // Close the master copy (the tty must die with the child), then
        // replace this process with the wrapper shell. No allocation below:
        // the parent's heap may be mid-mutation at fork time.
        unsafe { libc::close(master) };
        unsafe {
            libc::execve(
                b"/bin/sh\0".as_ptr().cast::<libc::c_char>(),
                argv_ptrs.as_ptr(),
                envp_ptrs.as_ptr(),
            );
        }
        // execve failed (the Mole path is broken): leave a trace on the
        // session's stderr, which the parent drains like any other output.
        let message = b"sh: could not execute the session\n";
        unsafe {
            libc::write(
                libc::STDERR_FILENO,
                message.as_ptr().cast::<libc::c_void>(),
                message.len(),
            );
        }
        unsafe { libc::_exit(127) };
    }

    // The parent: non-blocking drain of the master.
    let flags = unsafe { libc::fcntl(master, libc::F_GETFL) };
    if flags >= 0 {
        unsafe { libc::fcntl(master, libc::F_SETFL, flags | libc::O_NONBLOCK) };
    }

    let deadline = Instant::now() + session.timeout;
    let mut raw: Vec<u8> = Vec::new();
    let mut buf = [0u8; 8192];
    let mut exit_code: Option<i32> = None;
    let mut timed_out = false;
    let mut stopped = false; // the group already received its SIGTERM
    let mut kill_at: Option<Instant> = None;
    let mut tap = SegmentTap::default();
    let mut emitted = 0usize;

    loop {
        // Cancellation or timeout: SIGTERM the whole process group once —
        // the forkpty child is the session leader, so its pid is the pgid —
        // then SIGKILL after the grace period.
        if !stopped {
            if cancel.load(Ordering::SeqCst) {
                unsafe { libc::kill(-pid, libc::SIGTERM) };
                stopped = true;
                kill_at = Some(Instant::now() + KILL_GRACE);
            } else if Instant::now() >= deadline {
                timed_out = true;
                unsafe { libc::kill(-pid, libc::SIGTERM) };
                stopped = true;
                kill_at = Some(Instant::now() + KILL_GRACE);
            }
        }
        if let Some(at) = kill_at {
            if Instant::now() >= at {
                unsafe { libc::kill(-pid, libc::SIGKILL) };
                kill_at = None;
            }
        }

        // Drain whatever the session wrote this round.
        let mut pollfd = libc::pollfd {
            fd: master,
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe { libc::poll(&mut pollfd, 1, 25) };
        if ready > 0 {
            drain_available(master, &mut buf, &mut raw);
            if let Some(callback) = progress {
                tap.push(&raw[emitted..], callback, false);
                emitted = raw.len();
            }
        }

        // Reap the child; once it is gone, take the last bytes and finish.
        let mut status: libc::c_int = 0;
        let reaped = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        if reaped == pid {
            exit_code = Some(wait_status_code(status));
            drain_available(master, &mut buf, &mut raw);
            break;
        }
        if reaped < 0 {
            // The child cannot be waited for any more (ECHILD and friends):
            // finish rather than spin forever.
            break;
        }
    }

    if let Some(callback) = progress {
        tap.push(&raw[emitted..], callback, true);
    }
    unsafe { libc::close(master) };

    Ok(PtyOutcome {
        text: clean_pty_text(&raw),
        exit_code: exit_code.unwrap_or(-1),
        timed_out,
        cancelled: cancel.load(Ordering::SeqCst),
    })
}

/// Read the master until it would block or the slave side is gone. On a pty
/// master, EIO means every slave descriptor is closed — the session ended.
fn drain_available(master: libc::c_int, buf: &mut [u8], raw: &mut Vec<u8>) {
    loop {
        let read = unsafe {
            libc::read(
                master,
                buf.as_mut_ptr().cast::<libc::c_void>(),
                buf.len(),
            )
        };
        if read > 0 {
            raw.extend_from_slice(&buf[..read as usize]);
            continue;
        }
        let errno = unsafe { *libc::__error() };
        if read == 0 || errno == libc::EAGAIN || errno == libc::EIO {
            return;
        }
        if errno == libc::EINTR {
            continue;
        }
        return;
    }
}

/// The exit code of a reaped child: its own code when it exited,
/// `128 + signal` when a signal killed it (the spike's convention).
fn wait_status_code(status: libc::c_int) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status) as i32
    } else if libc::WIFSIGNALED(status) {
        128 + libc::WTERMSIG(status) as i32
    } else {
        -1
    }
}

// ---------------------------------------------------------------------------
// Async wrapper
// ---------------------------------------------------------------------------

/// Run a pty session from async code. The blocking session lives in
/// `spawn_blocking`; the existing cancellation pattern (a `watch` channel) is
/// bridged onto the atomic flag the session polls, so a cancellation stops
/// the process group and the captured text still arrives. The wrapper always
/// waits for the session to finish — the blocking task reaps its child — and
/// marks the outcome cancelled when the watch fired.
pub(crate) async fn run_pty_session_async(
    session: PtySession,
    cancelled: watch::Receiver<bool>,
) -> Result<PtyOutcome, MoleError> {
    run_pty_session_async_observed(session, cancelled, None).await
}

/// The async wrapper of [`run_pty_session_observed`]: the observer rides
/// into the blocking thread and fires from there.
pub(crate) async fn run_pty_session_async_observed(
    session: PtySession,
    cancelled: watch::Receiver<bool>,
    progress: Option<PtyProgress>,
) -> Result<PtyOutcome, MoleError> {
    let cancel = Arc::new(AtomicBool::new(false));

    let cancel_for_blocking = Arc::clone(&cancel);
    let handle = tokio::task::spawn_blocking(move || {
        run_pty_session_observed(&session, &cancel_for_blocking, progress.as_ref())
    });

    // Watch channel → atomic flag: the session's cancellation pattern.
    // A clone of the receiver survives the watcher, so a cancellation sent
    // just before the session finished is still observed below.
    let peek = cancelled.clone();
    let cancel_for_watch = Arc::clone(&cancel);
    let watcher = tokio::spawn(async move {
        let mut cancelled = cancelled;
        let _ = cancelled.wait_for(|value| *value).await;
        cancel_for_watch.store(true, Ordering::SeqCst);
    });

    // The session runs to completion and its handle is awaited exactly once:
    // the watcher only latches the flag (the session then stops its group
    // and returns). The old `select!` on the handle polled it a second time
    // here and panicked with "JoinHandle polled after completion" on every
    // normal finish.
    let joined = handle.await.map_err(|error| MoleError::Launch {
        detail: error.to_string(),
    })?;
    watcher.abort();
    let mut outcome = joined?;
    outcome.cancelled = cancel.load(Ordering::SeqCst) || *peek.borrow();
    Ok(outcome)
}

/// Splits the pty byte stream into complete segments (`\n` and `\r` both
/// end one — a tty spinner repaints its line with `\r`) and hands each to the
/// observer as ANSI-free trimmed text. An incomplete tail waits for the next
/// read; the final flush emits it.
#[derive(Default)]
pub(crate) struct SegmentTap {
    pending: String,
}

impl SegmentTap {
    pub(crate) fn push(&mut self, bytes: &[u8], callback: &PtyProgress, flush: bool) {
        if !bytes.is_empty() {
            self.pending.push_str(&String::from_utf8_lossy(bytes));
        }
        let mut start = 0;
        for (index, character) in self.pending.char_indices() {
            if character == '\n' || character == '\r' {
                emit_segment(&self.pending[start..index], callback);
                start = index + character.len_utf8();
            }
        }
        self.pending.drain(..start);
        if flush && !self.pending.is_empty() {
            emit_segment(&self.pending, callback);
            self.pending.clear();
        }
    }
}

fn emit_segment(segment: &str, callback: &PtyProgress) {
    let cleaned = crate::strip_ansi(segment);
    let trimmed = cleaned.trim();
    if !trimmed.is_empty() {
        callback(trimmed);
    }
}

// ---------------------------------------------------------------------------
// Text cleanup
// ---------------------------------------------------------------------------

/// The display text of a pty session: ANSI escape sequences removed with the
/// existing [`crate::strip_ansi`], then the tty-only noise dropped — the
/// `\r`-joined spinner frames (`⠖`-family braille characters with their
/// messages) and the erase-line remnants they leave. Lines that survive are
/// trimmed; a line whose every segment is a spinner frame disappears.
pub(crate) fn clean_pty_text(raw: &[u8]) -> String {
    let text = crate::strip_ansi(&String::from_utf8_lossy(raw));
    filter_spinner_frames(&text)
}

fn filter_spinner_frames(text: &str) -> String {
    let mut kept_lines: Vec<String> = Vec::new();
    for line in text.split('\n') {
        // A tty line can hold many spinner frames separated by carriage
        // returns; every real segment is kept, every frame is dropped.
        let mut kept_segments: Vec<&str> = Vec::new();
        for segment in line.split('\r') {
            let trimmed = segment.trim();
            if trimmed.is_empty() || trimmed.starts_with(SPINNER_FRAMES) {
                continue;
            }
            kept_segments.push(trimmed);
        }
        if !kept_segments.is_empty() {
            kept_lines.push(kept_segments.join("\n"));
        }
    }
    kept_lines.join("\n")
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf, time::Duration};

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-sudo-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn plain_session(argv: Vec<String>, timeout: Duration) -> PtySession {
        PtySession {
            argv,
            env: sudo_session_env("/Users/tester"),
            timeout,
        }
    }

    /// The wrapper argv is `sh -c <constant script> <mo> <args…>`: the user
    /// strings travel as argv elements (`$0`, `$@`), never inside the script
    /// text, so a path with spaces or shell metacharacters cannot inject.
    #[test]
    fn wrapper_argv_has_no_shell_interpolation() {
        let argv = sudo_session_argv(
            "/opt/homebrew/bin/mo",
            &["clean".to_owned(), "--dry-run".to_owned()],
        );
        assert_eq!(argv[0], "sh");
        assert_eq!(argv[1], "-c");
        assert_eq!(argv[2], SUDO_WRAPPER_SCRIPT);
        assert_eq!(argv[3], "/opt/homebrew/bin/mo");
        assert_eq!(argv[4], "clean");
        assert_eq!(argv[5], "--dry-run");

        let nasty = sudo_session_argv(
            "/tmp/my mo; rm -rf /",
            &["a b".to_owned(), "$(whoami)".to_owned()],
        );
        assert_eq!(nasty[2], SUDO_WRAPPER_SCRIPT, "the script stays constant");
        assert_eq!(nasty[3], "/tmp/my mo; rm -rf /");
        assert_eq!(nasty[4], "a b");
        assert_eq!(nasty[5], "$(whoami)");

        // No arguments: the wrapper still execs Mole (with an empty `$@`).
        let bare = sudo_session_argv("/opt/homebrew/bin/mo", &[]);
        assert_eq!(bare.len(), 4);
    }

    /// The session environment carries the explicit HOME, a non-empty USER
    /// (the fallback chain) mirrored into LOGNAME, and the controlled PATH.
    #[test]
    fn session_env_carries_home_user_and_path() {
        let env = sudo_session_env("/Users/tester");
        let get = |key: &str| {
            env.iter()
                .find(|(name, _)| name == key)
                .map(|(_, value)| value.as_str())
        };
        assert_eq!(get("HOME"), Some("/Users/tester"));
        assert_eq!(get("PATH"), Some(crate::CHILD_PATH));
        let user = get("USER").expect("USER is present");
        assert!(!user.is_empty());
        assert_eq!(get("LOGNAME"), Some(user), "LOGNAME mirrors USER");
        assert!(get("TERM").is_some());
    }

    /// The pty mechanism end to end with a harmless script (no sudo, no
    /// dialog): the merged session text is captured and the exit code kept.
    #[test]
    fn pty_session_captures_output_and_exit_code() {
        let session = plain_session(
            vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                "printf 'hello pty\\n'; printf 'warn line\\n' >&2; exit 3".to_owned(),
            ],
            Duration::from_secs(10),
        );
        let outcome = run_pty_session(&session, &AtomicBool::new(false)).expect("session runs");
        assert_eq!(outcome.exit_code, 3);
        assert!(outcome.text.contains("hello pty"));
        assert!(outcome.text.contains("warn line"), "stderr merges into the session");
        assert!(!outcome.timed_out);
        assert!(!outcome.cancelled);
    }

    /// ANSI paint and the tty spinner frames are cleaned from the captured
    /// text; real output around them survives.
    #[test]
    fn pty_text_cleans_ansi_and_spinner_frames() {
        // A spinner frame stream (`\r`-joined braille frames), an erase-line
        // remnant, painted real output and a summary heading.
        let raw = "Cleaning\x1b[32mok\x1b[0m\r\x1b[2K  \u{2816} Scanning 267 items...\r  \u{2832} Scanning 267 items...\r\x1b[2K\n======\nCleanup complete\n".as_bytes();
        let cleaned = clean_pty_text(raw);
        assert!(cleaned.contains("Cleaningok"), "the painted text keeps its words: {cleaned:?}");
        assert!(cleaned.contains("Cleanup complete"));
        assert!(!cleaned.contains("Scanning"), "spinner frames are dropped");
        assert!(!cleaned.contains('\u{1b}'), "no escape survives");
        assert!(!cleaned.contains('\r'), "no carriage return survives");
    }

    /// The frame filter keeps real segments of a mixed line and drops lines
    /// that are nothing but frames.
    #[test]
    fn spinner_filter_keeps_real_segments() {
        assert_eq!(filter_spinner_frames("keep\r  \u{2816} Scanning…\rkeep2"), "keep\nkeep2");
        assert_eq!(filter_spinner_frames("  \u{2832} Scanning…\r  \u{2834} Scanning…"), "");
        assert_eq!(filter_spinner_frames("plain\n"), "plain");
        // A line that merely contains a braille character mid-text is kept.
        assert_eq!(filter_spinner_frames("path \u{2816} inside"), "path \u{2816} inside");
    }

    /// Cancellation stops the process group: the session returns, the child
    /// (a session leader that exec'd `sleep`) is dead.
    #[test]
    fn pty_session_cancel_kills_the_process_group() {
        let dir = scratch("cancel");
        let pid_file = dir.join("pid");
        let session = plain_session(
            vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                format!("printf '%s' \"$$\" > '{}'; exec /bin/sleep 30", pid_file.display()),
            ],
            Duration::from_secs(30),
        );

        let cancel = Arc::new(AtomicBool::new(false));
        let cancel_for_thread = Arc::clone(&cancel);
        let handle = std::thread::spawn(move || run_pty_session(&session, &cancel_for_thread));

        // Wait until the child started and reported its pid.
        let pid = loop {
            if let Ok(text) = fs::read_to_string(&pid_file) {
                if let Ok(pid) = text.trim().parse::<libc::pid_t>() {
                    break pid;
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        };
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "the child runs before cancel");

        cancel.store(true, Ordering::SeqCst);
        let outcome = handle
            .join()
            .expect("the session thread finishes")
            .expect("the session returns");
        assert!(outcome.cancelled);
        assert!(!outcome.timed_out);

        for _ in 0..100 {
            if unsafe { libc::kill(pid, 0) } == -1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "the group is dead");
        let _ = fs::remove_dir_all(&dir);
    }

    /// The timeout bound stops the session too: `timed_out` is set and the
    /// sleeping child is gone (SIGTERM, since `sleep` does not trap it).
    #[test]
    fn pty_session_timeout_stops_the_session() {
        let session = plain_session(
            vec!["/bin/sh".to_owned(), "-c".to_owned(), "exec /bin/sleep 30".to_owned()],
            Duration::from_millis(150),
        );
        let outcome = run_pty_session(&session, &AtomicBool::new(false)).expect("session runs");
        assert!(outcome.timed_out);
        assert!(!outcome.cancelled);
        assert_eq!(outcome.exit_code, 143, "SIGTERM killed the child");
    }

    /// The async wrapper bridges the watch-channel cancellation onto the
    /// session: the sender fires, the outcome is marked cancelled and the
    /// child is reaped.
    #[tokio::test]
    async fn pty_session_async_cancel_reports_cancelled() {
        let dir = scratch("async-cancel");
        let pid_file = dir.join("pid");
        let session = plain_session(
            vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                format!("printf '%s' \"$$\" > '{}'; exec /bin/sleep 30", pid_file.display()),
            ],
            Duration::from_secs(30),
        );
        let (sender, receiver) = watch::channel(false);

        let task = tokio::spawn(async move { run_pty_session_async(session, receiver).await });

        let pid = loop {
            if let Ok(text) = fs::read_to_string(&pid_file) {
                if let Ok(pid) = text.trim().parse::<libc::pid_t>() {
                    break pid;
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        sender.send_replace(true);

        let outcome = task.await.expect("join").expect("the cancelled session returns");
        assert!(outcome.cancelled);
        assert!(!outcome.timed_out);
        for _ in 0..100 {
            if unsafe { libc::kill(pid, 0) } == -1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "the group is dead");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A session that finishes on its own comes back through the async
    /// wrapper without a panic: the join handle is awaited exactly once (the
    /// old `select!` + `await` polled it twice and panicked with
    /// "JoinHandle polled after completion" — the acceptance bug B5).
    #[tokio::test]
    async fn pty_session_async_completes_normally() {
        let session = plain_session(
            vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                "printf 'done\\n'; exit 0".to_owned(),
            ],
            Duration::from_secs(10),
        );
        let (_sender, receiver) = watch::channel(false);
        let outcome = run_pty_session_async(session, receiver)
            .await
            .expect("a normally finished session returns");
        assert_eq!(outcome.exit_code, 0);
        assert!(outcome.text.contains("done"));
        assert!(!outcome.cancelled);
        assert!(!outcome.timed_out);
    }

    /// The test seam: `MOLE_GUI_SESSION_PATH` replaces the session's `PATH`
    /// (the stub-pty checks of CleanCheck rely on it); empty and unset values
    /// keep the controlled default.
    #[test]
    fn session_path_honors_the_test_seam() {
        let previous = std::env::var("MOLE_GUI_SESSION_PATH").ok();
        // SAFETY: this test owns the variable for its duration; no other
        // thread reads it (the tests that spawn sessions do not set it).
        unsafe { std::env::set_var("MOLE_GUI_SESSION_PATH", "/tmp/stubs") };
        assert_eq!(session_path(), format!("/tmp/stubs:{}", crate::CHILD_PATH));
        unsafe { std::env::set_var("MOLE_GUI_SESSION_PATH", "  ") };
        assert_eq!(session_path(), crate::CHILD_PATH);
        match previous {
            Some(value) => unsafe { std::env::set_var("MOLE_GUI_SESSION_PATH", value) },
            None => unsafe { std::env::remove_var("MOLE_GUI_SESSION_PATH") },
        }
    }

    /// A broken Mole path surfaces as the shell's own exec failure: exit 127
    /// and the shell's message on the session text (the wrapper's `exec`
    /// runs inside the session, so the failure is captured like any output).
    #[test]
    fn pty_session_reports_a_failed_exec() {
        let session = plain_session(
            vec![
                "/bin/sh".to_owned(),
                "-c".to_owned(),
                "exec /nonexistent/mole-mo clean".to_owned(),
            ],
            Duration::from_secs(10),
        );
        let outcome = run_pty_session(&session, &AtomicBool::new(false)).expect("session runs");
        assert_ne!(outcome.exit_code, 0, "the failed exec is reported");
        assert!(
            outcome.text.contains("nonexistent"),
            "the shell's exec message reaches the session text: {}",
            outcome.text
        );
    }
}