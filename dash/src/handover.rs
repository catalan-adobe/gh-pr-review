//! Handing the terminal over to a program (`$EDITOR`, the pager, a shell, an agent) and taking it back.
//!
//! The dashboard leaves the alternate screen and raw mode, runs the program with the terminal, waits for it, then
//! restores its screen and draws again: also when the program fails, can't start, is killed or stopped.
//!
//! The program inherits stdin, stdout and stderr, and runs in a process group of its own, which is made the terminal's
//! foreground group before it reads (in the program's process before exec, and by the dashboard after the spawn,
//! whichever comes first; SIGTTOU, which that switch sends to a group in the background, is ignored meanwhile). So the
//! terminal's ctrl+c, ctrl+\ and ctrl+z go to the program's group only: not to the dashboard, nor to another process of
//! the dashboard's group (a `tee` its output goes through). What it needs:
//! - The program ends, or is stopped: the dashboard's group takes the terminal back (`Terminal::reclaim`). Stopped
//!   (ctrl+z): the dashboard stops its own group too, as ctrl+z would have, so the shell that started it gets the
//!   terminal; once continued (`fg`), it gives the terminal back to the program's group, continues it, and waits again.
//! - Its terminal modes: the program may die with any (a killed editor, echo off). The dashboard saves the cooked modes
//!   before the handover and sets them again before raw mode, so the next program, and the shell after a quit, get
//!   them (the event loop's `Screen`).
//! - The dashboard catches SIGINT and SIGQUIT with a handler that does nothing while the program runs
//!   (`sys::catch_terminal_signals`): without a terminal to switch, they would reach both. A caught signal goes back to
//!   its default action in a program that starts; an ignored one would stay ignored, in the program and in every
//!   command a worker starts meanwhile.
//! - A program that takes the terminal for a process group of its own (a shell with job control) and dies before it
//!   gives it back: the dashboard takes it back too.
//! - The input thread reads no key meant for the program: it is paused first, and the program starts only once it has
//!   stopped at the gate, or ended (`InputGate`, `pause_input`).
//!
//! Meanwhile the workers go on (status, show, the jobs): their messages wait in the channel, and nothing draws.

use std::io::{self, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// A program to hand the terminal to.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Program {
    pub argv: Vec<String>,
    /// Where it runs; `None`: the dashboard's folder.
    pub cwd: Option<PathBuf>,
    /// Added to the dashboard's environment.
    pub env: Vec<(String, String)>,
    /// Its stdin instead of the terminal's (the pager's text); `None`: the terminal.
    pub stdin: Option<Vec<u8>>,
}

/// How a program ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Exited(i32),
    /// A signal ended it.
    Signaled(i32),
    /// It could not start, or the screen could not be left.
    Failed(String),
}

impl Outcome {
    /// What the message line says after it, for the program `what` ("the shell"); true when it is an error.
    pub fn describe(&self, what: &str) -> (String, bool) {
        match self {
            Outcome::Exited(0) => (format!("Back from {what}"), false),
            Outcome::Exited(code) => (format!("Back from {what}: it exited with code {code}"), true),
            Outcome::Signaled(sig) => (format!("Back from {what}: signal {sig} ended it"), true),
            Outcome::Failed(e) => (format!("Could not run {what}: {e}"), true),
        }
    }
}

/// The dashboard's screen: leaving it hands the terminal over, entering it takes the terminal back (and makes the next
/// frame a full redraw).
pub trait Screen {
    fn leave(&mut self) -> io::Result<()>;
    fn enter(&mut self) -> io::Result<()>;
}

/// Hands the terminal to `program` and takes it back once it ends, whatever way it ends. An error only when the screen
/// can't be entered again.
pub fn hand_over(screen: &mut impl Screen, program: &Program) -> io::Result<Outcome> {
    let signals = crate::sys::catch_terminal_signals();
    // The switches of the foreground group, from here to the screen's return.
    let ttou = crate::sys::ignore_ttou();
    let outcome = match screen.leave() {
        Ok(()) => run(program),
        Err(e) => Outcome::Failed(format!("could not leave the dashboard's screen: {e}")),
    };
    crate::sys::reclaim_terminal();
    let entered = screen.enter();
    drop(ttou);
    // Raw mode is back: ctrl+c is a key again.
    drop(signals);
    entered.map(|()| outcome)
}

/// Runs `program` in a process group of its own, the terminal's foreground group (when the dashboard's group is), and
/// waits for it; ctrl+z on it stops the dashboard too, until `fg`. SIGTTOU is ignored meanwhile.
pub fn run(program: &Program) -> Outcome {
    use std::os::unix::process::{CommandExt, ExitStatusExt};
    let Some((prog, args)) = program.argv.split_first() else {
        return Outcome::Failed("no command".into());
    };
    let _ttou = crate::sys::ignore_ttou();
    let terminal = crate::sys::Terminal::foreground();
    let mut cmd = Command::new(prog);
    cmd.args(args).process_group(0);
    if let Some(cwd) = &program.cwd {
        cmd.current_dir(cwd);
    }
    for (k, v) in &program.env {
        cmd.env(k, v);
    }
    if program.stdin.is_some() {
        cmd.stdin(Stdio::piped());
    }
    if let Some(t) = &terminal {
        let fd = t.fd();
        // SAFETY: take_terminal_in_child makes async-signal-safe calls only.
        unsafe { cmd.pre_exec(move || crate::sys::take_terminal_in_child(fd)) };
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            if let Some(t) = &terminal {
                t.reclaim();
            }
            return Outcome::Failed(format!("cannot run {prog}: {e}"));
        }
    };
    let pid = child.id();
    let pgid = i32::try_from(pid).unwrap_or(0);
    if let Some(t) = &terminal {
        t.give(pgid);
    }
    // The text goes in from a thread: a pager reads it as it shows it, and may quit before the end (the write then
    // fails, quietly).
    let writer = match (program.stdin.clone(), child.stdin.take()) {
        (Some(bytes), Some(mut pipe)) => Some(thread::spawn(move || {
            let _ = pipe.write_all(&bytes);
        })),
        _ => None,
    };
    // Waited for here, not with `child.wait`: a stop is seen too.
    let status = loop {
        match crate::sys::wait_child(pid) {
            Ok(crate::sys::Waited::Ended(raw)) => break Ok(std::process::ExitStatus::from_raw(raw)),
            Ok(crate::sys::Waited::Stopped) => {
                if let Some(t) = &terminal {
                    t.reclaim();
                    // As ctrl+z would have: the shell that started the dashboard gets the terminal. Continued in the
                    // background (`bg`), the dashboard stops again: the program reads the terminal only in front.
                    loop {
                        crate::sys::stop_own_group();
                        if t.is_foreground() {
                            break;
                        }
                        thread::sleep(Duration::from_millis(50));
                    }
                    t.give(pgid);
                }
                crate::sys::signal_group(pid, crate::sys::SIGCONT);
            }
            Err(e) => break Err(e),
        }
    };
    if let Some(t) = &terminal {
        t.reclaim();
    }
    if let Some(w) = writer {
        let _ = w.join();
    }
    match status {
        Ok(s) => match (s.code(), s.signal()) {
            (Some(code), _) => Outcome::Exited(code),
            (None, Some(sig)) => Outcome::Signaled(sig),
            (None, None) => Outcome::Failed("it ended without an exit status".into()),
        },
        Err(e) => Outcome::Failed(e.to_string()),
    }
}

/// How `InputGate::pause` ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pause {
    /// The input thread waits at the gate.
    Paused,
    /// The input thread has ended: it reads nothing either.
    Exited,
    /// It did not come to the gate in time: it may still read.
    TimedOut,
}

/// Pauses the input thread before a handover, for at most `timeout`. An error, with the gate open again, when it did
/// not stop in time: the program does not start, so no key of its can go to the dashboard.
pub fn pause_input(gate: &InputGate, timeout: Duration) -> io::Result<()> {
    match gate.pause(timeout) {
        Pause::Paused | Pause::Exited => Ok(()),
        Pause::TimedOut => {
            gate.resume();
            Err(io::Error::other("the dashboard's input did not pause in time (try again)"))
        }
    }
}

/// Pauses the thread that reads the terminal's input while a program has the terminal: that thread waits here before
/// each read (`wait_open`), and `pause` returns once it does.
#[derive(Debug, Default)]
pub struct InputGate {
    state: Mutex<GateState>,
    cv: Condvar,
}

#[derive(Debug, Default)]
struct GateState {
    paused: bool,
    /// The input thread waits at the gate.
    idle: bool,
    /// The input thread has ended.
    exited: bool,
}

impl InputGate {
    /// For the input thread, before it polls for input: waits while the gate is paused.
    pub fn wait_open(&self) {
        let Ok(mut g) = self.state.lock() else { return };
        while g.paused {
            g.idle = true;
            self.cv.notify_all();
            g = match self.cv.wait(g) {
                Ok(g) => g,
                Err(_) => return,
            };
        }
        g.idle = false;
    }

    /// For the input thread, when it ends: a pause no longer waits for it.
    pub fn exited(&self) {
        if let Ok(mut g) = self.state.lock() {
            g.exited = true;
        }
        self.cv.notify_all();
    }

    /// Stops the input thread before its next read, and waits for it to stop, at most `timeout`: `Paused` once it waits
    /// at the gate, `Exited` when it has ended, `TimedOut` else (it may still read).
    pub fn pause(&self, timeout: Duration) -> Pause {
        let Ok(mut g) = self.state.lock() else { return Pause::TimedOut };
        g.paused = true;
        let until = Instant::now() + timeout;
        loop {
            if g.idle {
                return Pause::Paused;
            }
            if g.exited {
                return Pause::Exited;
            }
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Pause::TimedOut;
            }
            g = match self.cv.wait_timeout(g, left) {
                Ok((g, _)) => g,
                Err(_) => return Pause::TimedOut,
            };
        }
    }

    pub fn resume(&self) {
        if let Ok(mut g) = self.state.lock() {
            g.paused = false;
            g.idle = false;
        }
        self.cv.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// The signal handlers are the process's: one handover at a time, as in the dashboard.
    static SERIAL: Mutex<()> = Mutex::new(());

    #[derive(Default)]
    struct FakeScreen {
        calls: Vec<&'static str>,
        fail_leave: bool,
    }

    impl Screen for FakeScreen {
        fn leave(&mut self) -> io::Result<()> {
            self.calls.push("leave");
            if self.fail_leave { Err(io::Error::other("no terminal")) } else { Ok(()) }
        }
        fn enter(&mut self) -> io::Result<()> {
            self.calls.push("enter");
            Ok(())
        }
    }

    fn sh(script: &str) -> Program {
        Program { argv: vec!["sh".into(), "-c".into(), script.into()], ..Program::default() }
    }

    /// The screen is entered again however the program ends: an exit code, a signal, a program that can't start, a
    /// screen that can't be left (then the program does not run).
    #[test]
    fn the_screen_comes_back_whatever_happens() {
        let _serial = SERIAL.lock().unwrap();
        let cases = [
            (sh("exit 0"), Outcome::Exited(0)),
            (sh("exit 3"), Outcome::Exited(3)),
            (sh("kill -TERM $$"), Outcome::Signaled(15)),
        ];
        for (program, want) in cases {
            let mut screen = FakeScreen::default();
            assert_eq!(hand_over(&mut screen, &program).unwrap(), want);
            assert_eq!(screen.calls, ["leave", "enter"]);
        }
        let mut screen = FakeScreen::default();
        let missing = Program { argv: vec!["/nonexistent/editor".into()], ..Program::default() };
        let Outcome::Failed(e) = hand_over(&mut screen, &missing).unwrap() else { panic!() };
        assert!(e.starts_with("cannot run /nonexistent/editor"), "{e}");
        assert_eq!(screen.calls, ["leave", "enter"]);
        let mut screen = FakeScreen { fail_leave: true, ..FakeScreen::default() };
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-handover-leave-{}", std::process::id()));
        let program = sh(&format!("touch '{}'", dir.display()));
        let Outcome::Failed(e) = hand_over(&mut screen, &program).unwrap() else { panic!() };
        assert!(e.contains("no terminal"), "{e}");
        assert!(!dir.exists(), "the program ran without the terminal");
        assert_eq!(screen.calls, ["leave", "enter"]);
    }

    /// ctrl+c reaches the whole foreground group: the dashboard drops it while the program runs, and the program,
    /// started with the default action, is ended by it. The dashboard's handler is back as it was afterwards.
    #[test]
    fn ctrl_c_goes_to_the_program_not_the_dashboard() {
        let _serial = SERIAL.lock().unwrap();
        let mut screen = FakeScreen::default();
        // The terminal's ctrl+c, as the group gets it: the dashboard (this test process), then the program.
        let program = sh("kill -INT $PPID; sleep 0.2; kill -INT $$; sleep 5");
        assert_eq!(hand_over(&mut screen, &program).unwrap(), Outcome::Signaled(2));
        assert_eq!(screen.calls, ["leave", "enter"]);
    }

    /// The program gets the folder, the environment and the stdin it is given.
    #[test]
    fn the_program_gets_its_folder_environment_and_stdin() {
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-handover-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let out = dir.join("out");
        let program = Program {
            argv: vec![
                "sh".into(),
                "-c".into(),
                format!("{{ pwd -P; echo \"$DASH_TEST\"; cat; }} >'{}'", out.display()),
            ],
            cwd: Some(dir.clone()),
            env: vec![("DASH_TEST".into(), "it's set".into())],
            stdin: Some(b"the delta\n".to_vec()),
        };
        assert_eq!(run(&program), Outcome::Exited(0));
        let real = dir.canonicalize().unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap(), format!("{}\nit's set\nthe delta\n", real.display()));
        // A pager that quits before reading it all: the write fails quietly.
        let big = Program { stdin: Some(vec![b'x'; 1 << 20]), ..sh("exit 0") };
        assert_eq!(run(&big), Outcome::Exited(0));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn outcomes_say_how_the_program_ended() {
        assert_eq!(Outcome::Exited(0).describe("the shell"), ("Back from the shell".into(), false));
        assert_eq!(
            Outcome::Exited(2).describe("the editor"),
            ("Back from the editor: it exited with code 2".into(), true)
        );
        assert_eq!(Outcome::Signaled(9).describe("pi").0, "Back from pi: signal 9 ended it");
        assert_eq!(Outcome::Failed("x".into()).describe("the pager").0, "Could not run the pager: x");
    }

    /// `pause` returns once the input thread waits at the gate, and it reads nothing until `resume`.
    #[test]
    fn the_input_thread_waits_while_paused() {
        let gate = Arc::new(InputGate::default());
        let reads = Arc::new(AtomicUsize::new(0));
        let (g, r) = (gate.clone(), reads.clone());
        thread::spawn(move || {
            loop {
                g.wait_open();
                r.fetch_add(1, Ordering::SeqCst);
                thread::sleep(Duration::from_millis(5));
            }
        });
        thread::sleep(Duration::from_millis(30));
        assert_eq!(gate.pause(Duration::from_secs(5)), Pause::Paused);
        let n = reads.load(Ordering::SeqCst);
        thread::sleep(Duration::from_millis(50));
        assert_eq!(reads.load(Ordering::SeqCst), n, "read while paused");
        gate.resume();
        thread::sleep(Duration::from_millis(50));
        assert!(reads.load(Ordering::SeqCst) > n);
        // No input thread: pause gives up at its timeout, and says so.
        let lone = InputGate::default();
        let start = Instant::now();
        assert_eq!(lone.pause(Duration::from_millis(100)), Pause::TimedOut);
        assert!(start.elapsed() < Duration::from_secs(2));
    }

    /// An input thread that does not come to the gate in time (stuck in a read): the handover is refused, and the gate
    /// is open again, so the thread is not left paused once it comes. One that has ended: nothing to wait for.
    #[test]
    fn an_input_thread_that_does_not_pause_stops_the_handover() {
        let gate = Arc::new(InputGate::default());
        let err = pause_input(&gate, Duration::from_millis(100)).unwrap_err();
        assert!(err.to_string().contains("did not pause in time"), "{err}");
        // The thread comes to the gate later: it is not held there.
        let (g, passed) = (gate.clone(), Arc::new(AtomicUsize::new(0)));
        let p = passed.clone();
        let t = thread::spawn(move || {
            g.wait_open();
            p.fetch_add(1, Ordering::SeqCst);
        });
        t.join().unwrap();
        assert_eq!(passed.load(Ordering::SeqCst), 1);
        // An input thread that has ended reads nothing: the pause goes on at once.
        let ended = InputGate::default();
        ended.exited();
        let start = Instant::now();
        assert_eq!(ended.pause(Duration::from_secs(5)), Pause::Exited);
        assert!(start.elapsed() < Duration::from_secs(1));
        assert!(pause_input(&ended, Duration::from_secs(5)).is_ok());
    }

    /// The program runs in a process group of its own, not the dashboard's (this test process's).
    #[test]
    fn the_program_gets_a_process_group_of_its_own() {
        let _serial = SERIAL.lock().unwrap();
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-handover-pgid-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let out = dir.join("pgid");
        let program = sh(&format!("ps -o pgid= -p $$ >'{}'", out.display()));
        let mut screen = FakeScreen::default();
        assert_eq!(hand_over(&mut screen, &program).unwrap(), Outcome::Exited(0));
        let pgid: u32 = std::fs::read_to_string(&out).unwrap().trim().parse().unwrap();
        let own = std::process::Command::new("ps")
            .args(["-o", "pgid=", "-p", &std::process::id().to_string()])
            .output()
            .unwrap();
        let own: u32 = String::from_utf8_lossy(&own.stdout).trim().parse().unwrap();
        assert_ne!(pgid, own);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
