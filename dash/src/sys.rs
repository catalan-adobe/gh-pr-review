//! The few Unix calls the dashboard makes without a crate: kill(2), setsid(2), flock(2), signal(3) and the terminal's
//! foreground process group (tcgetpgrp(3), tcsetpgrp(3), getpgrp(2)).
//!
//! Declared here once, for the CLI runner (`cli`, process groups with deadlines), the job launcher (`launcher`, jobs
//! in sessions of their own, and the jobs folder's lock) and the terminal handover (`handover`). All are plain integer
//! calls that touch no memory of ours.

use std::os::fd::AsRawFd;

unsafe extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
    fn setsid() -> i32;
    fn flock(fd: i32, operation: i32) -> i32;
    fn signal(sig: i32, handler: usize) -> usize;
    fn getpgrp() -> i32;
    fn tcgetpgrp(fd: i32) -> i32;
    fn tcsetpgrp(fd: i32, pgrp: i32) -> i32;
}

/// flock(2)'s exclusive lock: the same value on Linux and macOS (`<sys/file.h>`).
const LOCK_EX: i32 = 2;

pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;
/// SIGINT, SIGQUIT and SIGTTOU: the same numbers on Linux and macOS.
pub const SIGINT: i32 = 2;
pub const SIGQUIT: i32 = 3;
const SIGTTOU: i32 = 22;
/// signal(3)'s SIG_IGN, and its error value.
const SIG_IGN: usize = 1;
const SIG_ERR: usize = usize::MAX;
/// errno for "no permission": the process exists, as another user's.
const EPERM: i32 = 1;

/// Sends `signal` to the process group `pgid`. False when there is no such group (left, or never was).
pub fn signal_group(pgid: u32, signal: i32) -> bool {
    let Ok(pgid) = i32::try_from(pgid) else { return false };
    // SAFETY: kill(2) takes two integers; a negative pid names a process group.
    pgid > 1 && unsafe { kill(-pgid, signal) } == 0
}

/// Whether the process group `pgid` still has a member (a zombie counts until it is reaped).
pub fn group_exists(pgid: u32) -> bool {
    signal_group(pgid, 0)
}

/// Whether the process `pid` exists (signal 0 checks without sending anything; a zombie counts until it is reaped).
pub fn process_exists(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else { return false };
    if pid <= 1 {
        return false;
    }
    // SAFETY: as above.
    let sent = unsafe { kill(pid, 0) } == 0;
    sent || std::io::Error::last_os_error().raw_os_error() == Some(EPERM)
}

/// Makes the calling process the leader of a new session (and of a new process group in it), with no controlling
/// terminal. For `CommandExt::pre_exec`: setsid(2) is async-signal-safe.
pub fn new_session() -> std::io::Result<()> {
    // SAFETY: setsid(2) takes nothing and returns an integer.
    if unsafe { setsid() } == -1 { Err(std::io::Error::last_os_error()) } else { Ok(()) }
}

/// Takes an exclusive flock(2) on `file`, waiting for it. It is held until the file is closed (by any process that
/// shares the open file, none here), and is released if this process dies.
pub fn lock_exclusive(file: &std::fs::File) -> std::io::Result<()> {
    loop {
        // SAFETY: flock(2) takes a descriptor that `file` keeps open, and an integer.
        if unsafe { flock(file.as_raw_fd(), LOCK_EX) } == 0 {
            return Ok(());
        }
        let e = std::io::Error::last_os_error();
        if e.kind() != std::io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

/// Does nothing: the dashboard's handler for the terminal's SIGINT and SIGQUIT while a program it handed the terminal
/// to runs. A caught signal goes back to its default action in a program that starts (execve(2)), where an ignored
/// one would stay ignored: the program gets ctrl+c as usual.
extern "C" fn ignore_signal(_: i32) {}

/// The terminal's SIGINT and SIGQUIT (ctrl+c, ctrl+backslash) caught and dropped, until this is dropped: then their handlers
/// are back as they were.
pub struct TerminalSignals {
    previous: Vec<(i32, usize)>,
}

/// Catches SIGINT and SIGQUIT with a handler that does nothing (see `ignore_signal`).
pub fn catch_terminal_signals() -> TerminalSignals {
    let handler = ignore_signal as extern "C" fn(i32) as usize;
    let mut previous = Vec::new();
    for sig in [SIGINT, SIGQUIT] {
        // SAFETY: signal(3) takes an integer and a handler that is an `extern "C" fn(i32)` living for the program.
        let prev = unsafe { signal(sig, handler) };
        if prev != SIG_ERR {
            previous.push((sig, prev));
        }
    }
    TerminalSignals { previous }
}

impl Drop for TerminalSignals {
    fn drop(&mut self) {
        for (sig, prev) in self.previous.drain(..) {
            // SAFETY: as above; `prev` is what signal(3) returned for that signal.
            unsafe { signal(sig, prev) };
        }
    }
}

/// Makes this process's group the terminal's foreground group again, when a program left another one there (a shell
/// with job control that was killed before it could give the terminal back). SIGTTOU, which tcsetpgrp(3) sends to a
/// background group, is ignored meanwhile. Nothing without a terminal.
pub fn reclaim_terminal() {
    let Ok(tty) = std::fs::OpenOptions::new().read(true).write(true).open("/dev/tty") else { return };
    let fd = tty.as_raw_fd();
    // SAFETY: integer calls on a descriptor that `tty` keeps open.
    unsafe {
        let own = getpgrp();
        let fg = tcgetpgrp(fd);
        if fg == -1 || fg == own {
            return;
        }
        let prev = signal(SIGTTOU, SIG_IGN);
        tcsetpgrp(fd, own);
        if prev != SIG_ERR {
            signal(SIGTTOU, prev);
        }
    }
}
