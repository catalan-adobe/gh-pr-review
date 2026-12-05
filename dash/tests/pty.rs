//! The dashboard in a pseudo-terminal, end to end: `w` hands the terminal to a fake `$SHELL` (in the review worktree,
//! in cooked mode: it reads a line typed there), the dashboard comes back and draws again, saying how the shell ended;
//! ctrl+c while the shell runs ends the shell and not the dashboard; `q` quits with status 0. `m`, a model, enter and
//! `q` typed at once: the model is saved before the dashboard quits; `H`, a note, enter and `q`: the hold is.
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
    // ptsname's static buffer: one test at a time reads it.
    static PTSNAME: Mutex<()> = Mutex::new(());
    let _guard = PTSNAME.lock().unwrap_or_else(|e| e.into_inner());
    // SAFETY: integer calls; ptsname's static buffer is copied at once, under the lock.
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
    // The shell, run n: says where it runs, in which terminal mode and process groups (its own, the terminal's
    // foreground group, the dashboard's), reads a line, exits 4. Run 3 turns echo and line editing off and is killed.
    let shell = d.join("shell");
    std::fs::write(
        &shell,
        format!(
            r#"#!/bin/sh
d='{0}'
n=$(cat "$d/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$d/n"
if [ "$n" = 3 ]; then stty -echo -icanon; kill -KILL $$; fi
stty -a >"$d/stty.$n"
echo $(ps -o pgid= -p $$) $(ps -o tpgid= -p $$) $(ps -o pgid= -p $PPID) >"$d/pg.$n"
pwd -P >"$d/cwd.$n"
read line
echo "$line" >"$d/line.$n"
exit 4
"#,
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
    // The dashboard in a pipeline: its stderr goes through a sibling in its process group (as `2>&1 | tee` would),
    // which the terminal's ctrl+c must not reach. Its exit status goes to `rc`.
    let mut cmd = Command::new("sh");
    cmd.args([
        "-c",
        r#"exec 3>&1; { "$@" 2>&1 1>&3 3>&-; echo $? >"$DASH_RC"; } | sh -c 'echo $$ >"$DASH_SIB"; exec cat >/dev/null'"#,
        "sh",
        env!("CARGO_BIN_EXE_gh-pr-review-dash"),
        "--fixtures",
        &d.join("fx").display().to_string(),
    ])
    .env("DASH_RC", d.join("rc"))
    .env("DASH_SIB", d.join("sib"))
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

    let alive = |pid: &str| Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success();
    let words = |n: u32| -> Vec<String> {
        wait_file(&d.join(format!("stty.{n}"))).split_whitespace().map(String::from).collect()
    };

    wait_for(&out, "Run round 15");
    send(b"]jjjw");
    wait_for(&out, "the next round or preview of this PR resets it");
    send(b"\r");
    assert_eq!(wait_file(&d.join("cwd.1")).trim(), d.join("worktree").display().to_string());
    let stty = words(1);
    assert!(stty.iter().any(|w| w == "icanon") && stty.iter().any(|w| w == "isig"), "cooked mode: {stty:?}");
    assert!(stty.iter().any(|w| w == "echo"), "{stty:?}");
    // The shell's process group is the terminal's foreground group, and not the dashboard's.
    let pg = wait_file(&d.join("pg.1"));
    let pg: Vec<&str> = pg.split_whitespace().collect();
    assert_eq!(pg.len(), 3, "{pg:?}");
    assert_eq!(pg[1], pg[0], "the shell's group is the foreground group: {pg:?}");
    assert_ne!(pg[0], pg[2], "the shell runs in a group of its own, not the dashboard's: {pg:?}");
    // A line typed now is the shell's.
    send(b"hello\r");
    assert_eq!(wait_file(&d.join("line.1")), "hello\n");
    wait_for(&out, "Back from the shell: it exited with code 4");
    assert!(String::from_utf8_lossy(&out.lock().unwrap()).matches("\x1b[?1049h").count() >= 2);

    // ctrl+c while the shell runs: the shell ends; the dashboard stays, and so does the process next to it in its group.
    let sib = wait_file(&d.join("sib")).trim().to_string();
    send(b"w\r");
    wait_file(&d.join("cwd.2"));
    send(b"\x03");
    wait_for(&out, "Back from the shell: signal 2 ended it");
    assert!(!d.join("rc").exists(), "ctrl+c ended the dashboard");
    assert!(alive(&sib), "ctrl+c reached {sib}, in the dashboard's process group");

    // A shell that turns echo and line editing off and is killed: the next one gets the terminal as it was.
    send(b"w\r");
    wait_for(&out, "Back from the shell: signal 9 ended it");
    send(b"w\r");
    let stty = words(4);
    assert!(
        stty.iter().any(|w| w == "echo") && stty.iter().any(|w| w == "icanon"),
        "the modes the killed shell left: {stty:?}"
    );
    send(b"again\r");
    assert_eq!(wait_file(&d.join("line.4")), "again\n");
    wait_for(&out, "Back from the shell: it exited with code 4");

    // ctrl+z on the shell: it stops; the dashboard takes the terminal back, would stop too (it can't here: no shell
    // controls its group), gives the terminal back and continues the shell, which reads the next line.
    send(b"w\r");
    wait_file(&d.join("cwd.5"));
    send(b"\x1a");
    std::thread::sleep(Duration::from_millis(300));
    send(b"after\r");
    assert_eq!(wait_file(&d.join("line.5")), "after\n");
    wait_for(&out, "Back from the shell: it exited with code 4");
    assert!(alive(&sib));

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
    assert_eq!(wait_file(&d.join("rc")).trim(), "0", "the dashboard's exit status");
}

/// The dashboard on the fixtures in a pseudo-terminal of 120×40, its config and state in a folder of its own: the
/// folder, the child, the master (to type into) and what it wrote.
struct Fixtures {
    _dir: Dir,
    home: PathBuf,
    child: std::process::Child,
    master: File,
    out: Arc<Mutex<Vec<u8>>>,
}

fn start_on_fixtures(name: &str) -> Fixtures {
    start(name, false)
}

/// The dashboard on a CLI that prints the fixtures' `status.json` (`GH_PR_REVIEW_BIN`): not `--fixtures`, so that it
/// edits its config. Its other commands fail.
fn start_on_a_stub_cli(name: &str) -> Fixtures {
    start(name, true)
}

fn start(name: &str, stub_cli: bool) -> Fixtures {
    let dir = Dir(std::env::temp_dir().join(format!("gh-pr-review-dash-pty-{name}-{}", std::process::id())));
    let _ = std::fs::remove_dir_all(&dir.0);
    std::fs::create_dir_all(&dir.0).unwrap();
    let d = dir.0.canonicalize().unwrap();
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    let (master, slave_path) = open_pty();
    let slave = std::fs::OpenOptions::new().read(true).write(true).open(&slave_path).unwrap();
    let ws = Winsize { rows: 40, cols: 120, x: 0, y: 0 };
    // SAFETY: TIOCSWINSZ reads a winsize from a pointer that lives for the call.
    assert_eq!(unsafe { ioctl(std::os::fd::AsRawFd::as_raw_fd(&slave), TIOCSWINSZ, &ws as *const Winsize) }, 0);
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_gh-pr-review-dash"));
    if stub_cli {
        let bin = d.join("gh-pr-review");
        let status = fixtures.join("status.json");
        let script = format!("#!/bin/sh\n[ \"$1\" = status ] && exec cat '{}'\nexit 1\n", status.display());
        std::fs::write(&bin, script).unwrap();
        std::fs::set_permissions(&bin, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        cmd.env("GH_PR_REVIEW_BIN", &bin).env_remove("GH_PR_REVIEW_DASH_FIXTURES");
    } else {
        cmd.args(["--fixtures", &fixtures.display().to_string()]);
    }
    cmd.env("HOME", &d)
        .env("XDG_CONFIG_HOME", d.join("config"))
        .env("GH_PR_REVIEW_STATE", d.join("state"))
        .env("TERM", "xterm-256color")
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
    let child = cmd.spawn().unwrap();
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
    Fixtures { _dir: dir, home: d, child, master, out }
}

impl Fixtures {
    /// Waits up to 10 s for the dashboard to quit, with status 0; then its config file's JSON.
    fn quit_with_config(&mut self) -> serde_json::Value {
        let until = Instant::now() + Duration::from_secs(10);
        let status = loop {
            if let Some(s) = self.child.try_wait().unwrap() {
                break s;
            }
            assert!(Instant::now() < until, "the dashboard did not quit");
            std::thread::sleep(Duration::from_millis(20));
        };
        assert!(status.success(), "{status:?}");
        let config = self.home.join("config/gh-pr-review/config.json");
        let text = std::fs::read_to_string(&config).unwrap_or_else(|e| panic!("{}: {e}", config.display()));
        serde_json::from_str(&text).unwrap()
    }
}

/// `m`, a model, enter and `q` in one write (one batch of events): the dashboard saves `dash.model`, then quits.
#[test]
fn q_right_after_enter_saves_the_model_first() {
    let mut f = start_on_fixtures("model");
    wait_for(&f.out, "Run round 15");
    f.master.write_all(b"m").unwrap();
    wait_for(&f.out, "Model of the rounds");
    f.master.write_all(b"a/b\rq").unwrap();
    let saved = f.quit_with_config();
    assert_eq!(saved["dash"]["model"], "a/b", "{saved}");
}

/// `H`, a note, enter and `q` in one write: the dashboard writes the hold, then quits.
#[test]
fn q_right_after_enter_writes_the_hold_first() {
    let mut f = start_on_a_stub_cli("hold");
    wait_for(&f.out, "Run round 15");
    f.master.write_all(b"H").unwrap();
    wait_for(&f.out, "Optional: a note, why it waits");
    f.master.write_all(b"later\rq").unwrap();
    let saved = f.quit_with_config();
    assert_eq!(saved["hold"][0]["pr"], "github.com/acme/api#504", "{saved}");
    assert_eq!(saved["hold"][0]["note"], "later", "{saved}");
}

/// The mouse: captured in the lane view only (the terminal selects text by repository), so `v` turns its reports on
/// and off; a PR dragged onto a lane there (the terminal's SGR reports) moves there, and `q` waits for the edit, then
/// leaves the mouse to the terminal.
#[test]
fn the_mouse_in_the_lane_view() {
    const ON: &str = "\x1b[?1000h\x1b[?1002h\x1b[?1015h\x1b[?1006h";
    const OFF: &str = "\x1b[?1006l\x1b[?1015l\x1b[?1003l\x1b[?1002l\x1b[?1000l";
    let mut f = start_on_a_stub_cli("mouse");
    // The lanes the stub's status lists: a drop goes to a lane of the config only.
    let config = f.home.join("config/gh-pr-review");
    std::fs::create_dir_all(&config).unwrap();
    let lanes = r#"{"lanes": [{"name": "Widget export", "prs": ["github.com/acme/widgets#813"]}, {"name": "Proxy", "prs": []}]}"#;
    std::fs::write(config.join("config.json"), lanes).unwrap();
    let written = |f: &Fixtures| String::from_utf8_lossy(&f.out.lock().unwrap()).into_owned();
    wait_for(&f.out, "Run round 15");
    assert!(!written(&f).contains(ON), "by repository: no capture");
    // Each key's effect waited for in what the dashboard wrote after it.
    let type_then = |f: &mut Fixtures, keys: &[u8], raw: &str, shown: &str| {
        let from = f.out.lock().unwrap().len();
        f.master.write_all(keys).unwrap();
        let until = Instant::now() + Duration::from_secs(10);
        loop {
            let after = String::from_utf8_lossy(&f.out.lock().unwrap()[from..]).into_owned();
            if after.contains(raw) && squash(&after).contains(&squash(shown)) {
                return;
            }
            assert!(Instant::now() < until, "no {raw:?} and {shown:?} after {keys:?}: {:?}", squash(&after));
            std::thread::sleep(Duration::from_millis(20));
        }
    };
    type_then(&mut f, b"v", ON, "by lane");
    type_then(&mut f, b"v", OFF, "by repository");
    // The lane view again, the cursor on api#504 (NO LANE's first row), the list from its top: at 120×40 its first row
    // is the screen's fourth, widgets#813 the sixth, Proxy's header the twelfth (a blank line above Audit log's and
    // above Proxy's). Pressed on #813, dragged to Proxy (the footer names it), released there (1-based columns and
    // rows).
    type_then(&mut f, b"v", ON, "by lane");
    type_then(&mut f, b"\x1b[<0;11;6M\x1b[<32;11;12M", "", "release move widgets#813 to Proxy");
    f.master.write_all(b"\x1b[<0;11;12mq").unwrap();
    let saved = f.quit_with_config();
    let prs =
        |name: &str| saved["lanes"].as_array().unwrap().iter().find(|l| l["name"] == name).map(|l| l["prs"].clone());
    assert_eq!(prs("Proxy"), Some(serde_json::json!(["github.com/acme/widgets#813"])), "{saved}");
    assert_eq!(prs("Widget export"), Some(serde_json::json!([])), "{saved}");
    let out = written(&f);
    let (_, last) = out.rsplit_once(ON).unwrap();
    assert!(last.contains(OFF), "the mouse left to the terminal on quit");
    assert!(last.find(OFF) < last.rfind("\x1b[?1049l"), "before the alternate screen is left");
}
