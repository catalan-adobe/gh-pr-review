//! The dashboard in a pseudo-terminal, end to end: `w` hands the terminal to a fake `$SHELL` (in the review worktree,
//! in cooked mode: it reads a line typed there), the dashboard comes back and draws again, saying how the shell ended;
//! ctrl+c while the shell runs ends the shell and not the dashboard; `q` quits with status 0.
#![cfg(unix)]

use std::ffi::{CStr, c_char, c_ulong};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{FromRawFd, RawFd};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn posix_openpt(flags: i32) -> i32;
    fn grantpt(fd: i32) -> i32;
    fn unlockpt(fd: i32) -> i32;
    fn ptsname(fd: i32) -> *const c_char;
    fn ioctl(fd: i32, request: c_ulong, ...) -> i32;
    fn setsid() -> i32;
}

const O_RDWR: i32 = 2;
#[cfg(target_os = "macos")]
const O_NOCTTY: i32 = 0x20000;
#[cfg(not(target_os = "macos"))]
const O_NOCTTY: i32 = 0o400;
#[cfg(target_os = "macos")]
const TIOCSWINSZ: c_ulong = 0x8008_7467;
#[cfg(not(target_os = "macos"))]
const TIOCSWINSZ: c_ulong = 0x5414;
#[cfg(target_os = "macos")]
const TIOCSCTTY: c_ulong = 0x2000_7461;
#[cfg(not(target_os = "macos"))]
const TIOCSCTTY: c_ulong = 0x540E;

#[repr(C)]
struct Winsize {
    rows: u16,
    cols: u16,
    x: u16,
    y: u16,
}

/// A pseudo-terminal: its master, and its slave's path.
fn open_pty() -> (File, PathBuf) {
    // SAFETY: integer calls; ptsname's static buffer is copied at once (one test in this binary opens a pty).
    unsafe {
        let fd: RawFd = posix_openpt(O_RDWR | O_NOCTTY);
        assert!(fd >= 0, "posix_openpt");
        assert_eq!(grantpt(fd), 0);
        assert_eq!(unlockpt(fd), 0);
        let name = CStr::from_ptr(ptsname(fd)).to_str().unwrap().to_string();
        (File::from_raw_fd(fd), PathBuf::from(name))
    }
}

struct Dir(PathBuf);

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The screen's text as it was written: escape sequences (CSI) and whitespace left out, since the dashboard writes only
/// the cells that change and moves the cursor over the rest.
fn squash(text: &str) -> String {
    let mut out = String::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            if chars.peek() == Some(&'[') {
                chars.next();
                // Parameters and intermediates, then the final byte.
                for p in chars.by_ref() {
                    if ('@'..='~').contains(&p) {
                        break;
                    }
                }
            } else {
                chars.next();
            }
        } else if !c.is_whitespace() {
            out.push(c);
        }
    }
    out
}

/// Waits up to 10 s for the screen to show `needle` (squashed).
fn wait_for(out: &Arc<Mutex<Vec<u8>>>, needle: &str) {
    let needle = squash(needle);
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        let text = squash(&String::from_utf8_lossy(&out.lock().unwrap()));
        if text.contains(&needle) {
            return;
        }
        assert!(Instant::now() < until, "timed out waiting for {needle:?}; the screen's end: {:?}", {
            let n = text.chars().count().saturating_sub(1500);
            text.chars().skip(n).collect::<String>()
        });
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn wait_file(path: &Path) -> String {
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        if let Ok(t) = std::fs::read_to_string(path)
            && !t.is_empty()
        {
            return t;
        }
        assert!(Instant::now() < until, "no {}", path.display());
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn a_shell_takes_the_terminal_and_gives_it_back() {
    let dir = Dir(std::env::temp_dir().join(format!("gh-pr-review-dash-pty-{}", std::process::id())));
    let _ = std::fs::remove_dir_all(&dir.0);
    let d = &dir.0;
    std::fs::create_dir_all(d.join("fx/show")).unwrap();
    std::fs::create_dir_all(d.join("worktree")).unwrap();
    let d = d.canonicalize().unwrap();
    // The fixtures, with widgets#813's worktree here.
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let mut status: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(fixtures.join("status.json")).unwrap()).unwrap();
    for pr in status["prs"].as_array_mut().unwrap() {
        if pr["key"] == "github.com/acme/widgets#813" {
            pr["worktree"] = d.join("worktree").display().to_string().into();
        }
    }
    std::fs::write(d.join("fx/status.json"), status.to_string()).unwrap();
    for entry in std::fs::read_dir(fixtures.join("show")).unwrap() {
        let path = entry.unwrap().path();
        std::fs::copy(&path, d.join("fx/show").join(path.file_name().unwrap())).unwrap();
    }
    // The shell: says where it runs and in which terminal mode, reads a line, exits 4.
    let shell = d.join("shell");
    std::fs::write(
        &shell,
        format!(
            "#!/bin/sh\ncd_=$(pwd -P)\nstty -a >'{0}/stty'\necho \"$cd_\" >'{0}/cwd'\nread line\necho \"$line\" >'{0}/line'\nexit 4\n",
            d.display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&shell, std::fs::Permissions::from_mode(0o755)).unwrap();

    let (master, slave_path) = open_pty();
    let slave = std::fs::OpenOptions::new().read(true).write(true).open(&slave_path).unwrap();
    // 160×45: the list and the detail side by side.
    let ws = Winsize { rows: 45, cols: 160, x: 0, y: 0 };
    // SAFETY: TIOCSWINSZ reads a winsize from a pointer that lives for the call.
    assert_eq!(unsafe { ioctl(std::os::fd::AsRawFd::as_raw_fd(&slave), TIOCSWINSZ, &ws as *const Winsize) }, 0);
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_gh-pr-review-dash"));
    cmd.args(["--fixtures", &d.join("fx").display().to_string()])
        .env("SHELL", &shell)
        .env("HOME", &d)
        .env("XDG_CONFIG_HOME", d.join("config"))
        .env("GH_PR_REVIEW_STATE", d.join("state"))
        .env("TERM", "xterm-256color")
        .env_remove("NO_COLOR")
        .stdin(Stdio::from(slave.try_clone().unwrap()))
        .stdout(Stdio::from(slave.try_clone().unwrap()))
        .stderr(Stdio::from(slave));
    // SAFETY: setsid(2) and ioctl(2) are async-signal-safe; the new session takes the pty as its terminal.
    unsafe {
        cmd.pre_exec(|| {
            if setsid() == -1 || ioctl(0, TIOCSCTTY, 0) == -1 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    let mut child = cmd.spawn().unwrap();
    drop(cmd);

    let out = Arc::new(Mutex::new(Vec::new()));
    let mut reader = master.try_clone().unwrap();
    let sink = out.clone();
    std::thread::spawn(move || {
        let mut buf = [0u8; 65536];
        while let Ok(n) = reader.read(&mut buf) {
            if n == 0 {
                break;
            }
            sink.lock().unwrap().extend_from_slice(&buf[..n]);
        }
    });
    let mut master = master;
    let mut send = |s: &[u8]| master.write_all(s).unwrap();

    wait_for(&out, "widgets#813");
    send(b"Gkw");
    wait_for(&out, "the next round or preview of this PR resets it");
    send(b"\r");
    assert_eq!(wait_file(&d.join("cwd")).trim(), d.join("worktree").display().to_string());
    let stty = wait_file(&d.join("stty"));
    let words: Vec<&str> = stty.split_whitespace().collect();
    assert!(words.contains(&"icanon") && words.contains(&"isig"), "the shell runs in cooked mode: {stty}");
    // A line typed now is the shell's.
    send(b"hello\r");
    assert_eq!(wait_file(&d.join("line")), "hello\n");
    wait_for(&out, "Back from the shell: it exited with code 4");
    assert!(String::from_utf8_lossy(&out.lock().unwrap()).matches("\x1b[?1049h").count() >= 2);

    // ctrl+c while the shell runs: the shell ends, the dashboard stays.
    std::fs::remove_file(d.join("cwd")).unwrap();
    send(b"w\r");
    wait_file(&d.join("cwd"));
    send(b"\x03");
    wait_for(&out, "Back from the shell: signal 2 ended it");
    assert!(child.try_wait().unwrap().is_none(), "ctrl+c ended the dashboard");

    send(b"q");
    let until = Instant::now() + Duration::from_secs(10);
    let status = loop {
        if let Some(s) = child.try_wait().unwrap() {
            break s;
        }
        assert!(Instant::now() < until, "the dashboard did not quit");
        std::thread::sleep(Duration::from_millis(20));
    };
    assert!(status.success(), "{status:?}");
}
