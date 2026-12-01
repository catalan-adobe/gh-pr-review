//! The few Unix calls the dashboard makes without a crate: kill(2), setsid(2) and flock(2).
//!
//! Declared here once, for the CLI runner (`cli`, process groups with deadlines) and the job launcher (`launcher`, jobs
//! in sessions of their own, and the jobs folder's lock). All are plain integer calls that touch no memory of ours.

use std::os::fd::AsRawFd;

unsafe extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
    fn setsid() -> i32;
    fn flock(fd: i32, operation: i32) -> i32;
}

/// flock(2)'s exclusive lock: the same value on Linux and macOS (`<sys/file.h>`).
const LOCK_EX: i32 = 2;

pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;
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
