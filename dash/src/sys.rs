//! The few Unix calls the dashboard makes without a crate: kill(2), setsid(2), flock(2), signal(3), waitpid(2), the
//! terminal's foreground process group (tcgetpgrp(3), tcsetpgrp(3), getpgrp(2)) and its modes (tcgetattr(3),
//! tcsetattr(3)).
//!
//! Declared here once, for the CLI runner (`cli`, process groups with deadlines), the job launcher (`launcher`, jobs
//! in sessions of their own, and the jobs folder's lock) and the terminal handover (`handover`). All are plain integer
//! calls, but for waitpid, which writes one integer of ours, and the terminal's modes, which are copied as they are
//! into a buffer of ours larger than `struct termios` on Linux and macOS.

use std::os::fd::AsRawFd;

unsafe extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
    fn setsid() -> i32;
    fn flock(fd: i32, operation: i32) -> i32;
    fn signal(sig: i32, handler: usize) -> usize;
    fn getpgrp() -> i32;
    fn tcgetpgrp(fd: i32) -> i32;
    fn tcsetpgrp(fd: i32, pgrp: i32) -> i32;
    fn waitpid(pid: i32, status: *mut i32, options: i32) -> i32;
    fn tcgetattr(fd: i32, termios: *mut Termios) -> i32;
    fn tcsetattr(fd: i32, action: i32, termios: *const Termios) -> i32;
}

/// flock(2)'s exclusive lock, and its "do not wait": the same values on Linux and macOS (`<sys/file.h>`).
const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;

pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;
/// SIGINT, SIGQUIT and SIGTTOU: the same numbers on Linux and macOS.
pub const SIGINT: i32 = 2;
pub const SIGQUIT: i32 = 3;
const SIGTTOU: i32 = 22;
/// SIGTSTP and SIGCONT: the BSDs' numbers (macOS), and Linux's.
#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
const SIGTSTP: i32 = 18;
#[cfg(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
))]
pub const SIGCONT: i32 = 19;
#[cfg(not(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)))]
const SIGTSTP: i32 = 20;
#[cfg(not(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)))]
pub const SIGCONT: i32 = 18;
/// signal(3)'s SIG_DFL and SIG_IGN, and its error value.
const SIG_DFL: usize = 0;
const SIG_IGN: usize = 1;
const SIG_ERR: usize = usize::MAX;
/// waitpid(2)'s WUNTRACED, and tcsetattr(3)'s TCSANOW: the same values on Linux and macOS.
const WUNTRACED: i32 = 2;
const TCSANOW: i32 = 0;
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

/// Tries to take an exclusive flock(2) on `file` without waiting: false when another open file holds it.
pub fn try_lock_exclusive(file: &std::fs::File) -> std::io::Result<bool> {
    loop {
        // SAFETY: as above.
        if unsafe { flock(file.as_raw_fd(), LOCK_EX | LOCK_NB) } == 0 {
            return Ok(true);
        }
        let e = std::io::Error::last_os_error();
        match e.kind() {
            std::io::ErrorKind::Interrupted => continue,
            std::io::ErrorKind::WouldBlock => return Ok(false),
            _ => return Err(e),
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

/// SIGTTOU ignored until this is dropped: then its handler is back as it was. tcsetpgrp(3) and tcsetattr(3) from a
/// process group that is not the terminal's foreground group send it, and it would stop the dashboard.
pub struct IgnoreTtou(Option<usize>);

pub fn ignore_ttou() -> IgnoreTtou {
    // SAFETY: signal(3) takes two integers.
    let prev = unsafe { signal(SIGTTOU, SIG_IGN) };
    IgnoreTtou((prev != SIG_ERR).then_some(prev))
}

impl Drop for IgnoreTtou {
    fn drop(&mut self) {
        if let Some(prev) = self.0 {
            // SAFETY: as above; `prev` is what signal(3) returned.
            unsafe { signal(SIGTTOU, prev) };
        }
    }
}

/// The terminal's modes (`struct termios`), as tcgetattr(3) gives them: 60 bytes on Linux, 72 on macOS; the buffer
/// holds 256, aligned for the `unsigned long` fields.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Termios([u64; 32]);

/// The controlling terminal, when this process's group is its foreground group: a handover gives it to the program's
/// process group, and takes it back. `None` without a terminal, or when the dashboard runs in the background (it then
/// takes nothing from the group that has the terminal).
pub struct Terminal {
    tty: std::fs::File,
    own: i32,
}

impl Terminal {
    pub fn foreground() -> Option<Terminal> {
        let tty = std::fs::OpenOptions::new().read(true).write(true).open("/dev/tty").ok()?;
        // SAFETY: integer calls on a descriptor that `tty` keeps open.
        let (own, fg) = unsafe { (getpgrp(), tcgetpgrp(tty.as_raw_fd())) };
        (fg == own).then_some(Terminal { tty, own })
    }

    /// Its descriptor, for the program's `pre_exec` (`take_terminal_in_child`): open, and closed at exec.
    pub fn fd(&self) -> i32 {
        self.tty.as_raw_fd()
    }

    /// Makes the process group `pgid` the terminal's foreground group (SIGTTOU ignored meanwhile: `ignore_ttou`).
    pub fn give(&self, pgid: i32) -> bool {
        // SAFETY: integer calls on a descriptor that `tty` keeps open.
        unsafe { tcsetpgrp(self.fd(), pgid) == 0 }
    }

    /// Makes the dashboard's group the foreground group again.
    pub fn reclaim(&self) -> bool {
        self.give(self.own)
    }

    pub fn is_foreground(&self) -> bool {
        // SAFETY: as above.
        unsafe { tcgetpgrp(self.fd()) == self.own }
    }

    /// The terminal's modes now.
    pub fn modes(&self) -> Option<Termios> {
        let mut t = Termios([0; 32]);
        // SAFETY: tcgetattr(3) writes a `struct termios` (72 bytes at most) into a buffer of 256 that lives for the call.
        (unsafe { tcgetattr(self.fd(), &mut t) } == 0).then_some(t)
    }

    /// Sets the terminal's modes to `t`, as `modes` gave them.
    pub fn set_modes(&self, t: &Termios) -> bool {
        // SAFETY: tcsetattr(3) reads a `struct termios` from the buffer `modes` filled.
        unsafe { tcsetattr(self.fd(), TCSANOW, t) == 0 }
    }
}

/// In the program's process, between fork and exec (`pre_exec`), once it is in a process group of its own
/// (`process_group(0)`): makes that group the terminal `fd`'s foreground group before the program reads, SIGTTOU
/// ignored for the switch (a group in the background gets it), then gives SIGTTOU its default action for the program.
/// Async-signal-safe calls only. The dashboard makes the same switch after the spawn: whichever comes first.
pub fn take_terminal_in_child(fd: i32) -> std::io::Result<()> {
    // SAFETY: integer calls.
    unsafe {
        signal(SIGTTOU, SIG_IGN);
        tcsetpgrp(fd, getpgrp());
        signal(SIGTTOU, SIG_DFL);
    }
    Ok(())
}

/// How a child that `wait_child` waited for is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Waited {
    /// It ended: its wait status, for `ExitStatus::from_raw`.
    Ended(i32),
    /// It was stopped (ctrl+z): it is still there.
    Stopped,
}

/// Waits for the child `pid` to end or to stop (WUNTRACED).
pub fn wait_child(pid: u32) -> std::io::Result<Waited> {
    let pid = i32::try_from(pid).map_err(|_| std::io::Error::other("no such process"))?;
    loop {
        let mut status = 0;
        // SAFETY: waitpid(2) writes one integer that lives for the call.
        if unsafe { waitpid(pid, &mut status, WUNTRACED) } == -1 {
            let e = std::io::Error::last_os_error();
            if e.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        // WIFSTOPPED, on Linux and macOS: 0x7f in the low byte.
        return Ok(if status & 0xff == 0x7f { Waited::Stopped } else { Waited::Ended(status) });
    }
}

/// Stops this process's group (SIGTSTP), as ctrl+z would: the shell that started the dashboard gets the terminal back.
/// Returns once the group is continued (`fg`), or at once when the signal is discarded (a group no shell controls).
pub fn stop_own_group() {
    // SAFETY: kill(2) takes two integers; 0 names this process's group.
    unsafe { kill(0, SIGTSTP) };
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
