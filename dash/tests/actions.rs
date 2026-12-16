//! A PR's actions end to end: the keys, the workers (`show --json` from the fixtures, a fake CLI for `delta`), the
//! handover helper with a screen drawn on Ratatui's TestBackend, and fake programs (agent, `$SHELL`, `$EDITOR`,
//! `$PAGER`, `pbcopy`) that record their arguments, folder and environment and exit with a chosen code. After each
//! program the dashboard draws again, whole, and says how the program ended.
#![cfg(unix)]

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use gh_pr_review_dash::Event;
use gh_pr_review_dash::actions;
use gh_pr_review_dash::actions_app::{self, NeedsWorktree, Tools};
use gh_pr_review_dash::app::{App, Effect, Mode, WorkerMsg};
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::Config;
use gh_pr_review_dash::grouping::GroupId;
use gh_pr_review_dash::handover::{self, Outcome, Screen};
use gh_pr_review_dash::jobs::{CheckAnswer, Level};
use gh_pr_review_dash::jobs_app::Dialog;
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::model::{Hold, Lane, LoopDecision, Next, Stage};
use gh_pr_review_dash::theme::{Mode as ThemeMode, Theme};
use gh_pr_review_dash::turn_reads::{self, TurnReads};
use gh_pr_review_dash::ui;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant};

const KEY_813: &str = "github.com/acme/widgets#813";
const URL_813: &str = "https://github.com/acme/widgets/pull/813";
/// Selects widgets#813: the last row of the second group (widgets: NOW, HAND, WAIT, then it, superseded).
const ON_813: &str = "]jjj";

/// A folder for a test's files, removed at the end. Its name has a space and a quote, as a user's paths may.
struct Dir(PathBuf);

impl Dir {
    fn new(name: &str) -> Dir {
        let d = std::env::temp_dir().join(format!("gh-pr-review-dash-actions-{name}-{} it's", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        Dir(d.canonicalize().unwrap())
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }

    /// A program that records its arguments, folder and `DASH_SEEN` (the environment), reads its stdin when
    /// `stdin` is set, and exits with `code`.
    fn fake(&self, name: &str, code: i32, stdin: bool) -> PathBuf {
        let out = self.path(&format!("{name}.out"));
        let read = if stdin { "cat >\"$out.stdin\"" } else { ":" };
        let script = format!(
            "#!/bin/sh\nout='{}'\nprintf '%s\\n' \"$@\" >\"$out.args\"\npwd -P >\"$out.cwd\"\n{read}\nexit {code}\n",
            out.display().to_string().replace('\'', r"'\''")
        );
        let path = self.path(name);
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.path(name)).unwrap_or_default()
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fixtures() -> Source {
    Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures")))
}

/// The fixtures' app, with widgets#813's review worktree at `worktree` and the state folder at `state`.
fn app(dir: &Dir) -> App {
    let src = fixtures();
    let mut status = src.status(true).unwrap();
    let worktree = dir.path("worktree");
    std::fs::create_dir_all(&worktree).unwrap();
    status.prs.iter_mut().find(|p| p.key == KEY_813).unwrap().worktree = Some(worktree.display().to_string());
    let mut app = App::new(Config::default(), Theme::new(ThemeMode::Dark, "cyan", true, false), Keymap::default());
    let show = src.show(KEY_813, URL_813, None);
    app.set_status(status);
    app.set_show(KEY_813, show);
    app.state_root = Some(dir.path("state"));
    app.config_path = Some(dir.path("config.json"));
    app.tools = Tools { os: "linux".into(), ..Tools::default() };
    app
}

fn press(app: &mut App, keys: &str) {
    for c in keys.chars() {
        let ev = match c {
            '\n' => KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE),
            '\x1b' => KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE),
            '\t' => KeyEvent::new(KeyCode::Tab, KeyModifiers::NONE),
            c => KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE),
        };
        app.handle_key(ev);
    }
}

/// Runs the app's effects in worker threads and feeds it their answers until `done`, for at most 10 s.
fn pump(app: &mut App, source: &Source, done: impl Fn(&App) -> bool) {
    let (tx, rx) = mpsc::channel();
    let until = Instant::now() + Duration::from_secs(10);
    while !done(app) {
        assert!(Instant::now() < until, "not done in 10 s");
        for effect in app.effects.drain(..) {
            cli::spawn(source, effect, tx.clone());
        }
        if let Ok(Event::Worker(msg)) = rx.recv_timeout(Duration::from_millis(20)) {
            app.on_worker(msg);
        }
    }
}

/// The dashboard's screen on a TestBackend: leaving and entering are recorded, and entering clears it, as the real
/// one does, so that the next frame is drawn whole.
struct TestScreen {
    terminal: Terminal<TestBackend>,
    calls: Vec<&'static str>,
}

impl TestScreen {
    fn new() -> TestScreen {
        TestScreen { terminal: Terminal::new(TestBackend::new(120, 40)).unwrap(), calls: Vec::new() }
    }

    fn draw(&mut self, app: &mut App) -> String {
        app.size = (120, 40);
        self.terminal.draw(|f| ui::draw(f, app)).unwrap();
        let buf = self.terminal.backend().buffer();
        (0..buf.area.height)
            .map(|y| (0..buf.area.width).map(|x| buf[(x, y)].symbol()).collect::<String>() + "\n")
            .collect()
    }
}

impl Screen for TestScreen {
    fn leave(&mut self) -> std::io::Result<()> {
        self.calls.push("leave");
        Ok(())
    }

    fn enter(&mut self) -> std::io::Result<()> {
        self.calls.push("enter");
        // The test backend's error type is uninhabited: clearing it can't fail.
        let Ok(()) = self.terminal.clear();
        Ok(())
    }
}

/// What the event loop does with `app.handover`: hands the terminal over, says how the program ended, draws again.
fn hand_over(app: &mut App, screen: &mut TestScreen) -> (Outcome, String) {
    let h = app.handover.take().expect("a program to hand the terminal to");
    screen.draw(app);
    let outcome = handover::hand_over(screen, &h.program).unwrap();
    app.handover_done(&h, &outcome);
    let frame = screen.draw(app);
    assert_eq!(screen.calls[screen.calls.len() - 2..], ["leave", "enter"]);
    (outcome, frame)
}

fn message(app: &App) -> String {
    app.message.as_ref().map(|m| m.text.clone()).unwrap_or_default()
}

/// The brief for widgets#813, from its `show --json` fixture.
#[test]
fn the_brief_from_show_json() {
    let src = fixtures();
    let status = src.status(true).unwrap();
    let pr = status.find(KEY_813).unwrap();
    let show = src.show(KEY_813, URL_813, None).unwrap();
    insta::assert_snapshot!("brief_813", actions::brief(pr, &show, 1_795_684_320));
}

/// `a`: the brief (show --json as the PR's account, the file in the PR's folder, 0600), then the agent of
/// `dash.agent.command` in the review worktree, its placeholders quoted; it fails, and the dashboard comes back.
#[test]
fn ask_an_agent() {
    let dir = Dir::new("agent");
    let mut app = app(&dir);
    let agent = dir.fake("agent", 3, false);
    app.config.agent.command = format!(
        "{} \"Read {{brief}}\" {{pr}} N={{number}} {{url}} \"{{worktree}}\"",
        actions::shell_quote(&agent.display().to_string())
    );
    press(&mut app, ON_813);
    press(&mut app, "a");
    // First the warning: the review worktree is the tool's.
    assert!(matches!(&app.dialog, Some(Dialog::Session { need: NeedsWorktree::Agent, .. })));
    assert!(app.effects.is_empty());
    press(&mut app, "\n");
    assert!(matches!(app.dialog, Some(Dialog::Working { .. })));
    assert!(matches!(app.effects.last(), Some(Effect::Brief(_))));
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert!(app.dialog.is_none(), "{}", message(&app));

    let pr_dir = dir.path("state/github.com/acme/widgets/813");
    let briefs: Vec<PathBuf> = std::fs::read_dir(&pr_dir).unwrap().map(|e| e.unwrap().path()).collect();
    assert_eq!(briefs.len(), 1);
    let brief = &briefs[0];
    let name = brief.file_name().unwrap().to_str().unwrap();
    assert!(name.starts_with("brief-") && name.ends_with(".md"), "{name}");
    assert_eq!(std::fs::metadata(brief).unwrap().permissions().mode() & 0o777, 0o600);
    let text = std::fs::read_to_string(brief).unwrap();
    assert!(
        text.starts_with("# What next for acme/widgets#813?") && text.ends_with(&format!("{}\n", actions::QUESTION))
    );

    let mut screen = TestScreen::new();
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(3));
    let worktree = dir.path("worktree");
    assert_eq!(
        dir.read("agent.out.args"),
        format!("Read {}\n{KEY_813}\nN=813\n{URL_813}\n{}\n", brief.display(), worktree.display())
    );
    assert_eq!(dir.read("agent.out.cwd").trim(), worktree.display().to_string());
    assert!(message(&app).ends_with("it exited with code 3"), "{}", message(&app));
    assert!(
        frame.contains("gh pr-review")
            && frame.lines().any(|line| line
                .split_whitespace()
                .collect::<Vec<_>>()
                .windows(4)
                .any(|w| w == ["#813", "Run", "round", "15"])),
        "the dashboard is drawn again:\n{frame}"
    );
    assert!(frame.contains("it exited with code 3"), "{frame}");
}

/// `a` with a command that puts a placeholder in single quotes (a config the dashboard did not load, or changed since):
/// refused, saying why; no brief is written, nothing runs.
#[test]
fn an_agent_command_with_a_placeholder_in_single_quotes_is_refused() {
    let dir = Dir::new("agent-quotes");
    let mut app = app(&dir);
    app.config.agent.command = "agent 'Read {brief}'".into();
    press(&mut app, &format!("{ON_813}a\n"));
    assert!(app.dialog.is_none() && app.effects.is_empty() && app.handover.is_none());
    assert_eq!(
        message(&app),
        "dash.agent.command: {brief} is inside single quotes, where the shell does not expand it: put it outside \
         them, or in double quotes"
    );
    assert!(!dir.path("state").exists(), "a brief was written");
}

/// `w`: `$SHELL` in the review worktree, killed: the dashboard comes back and says so.
#[test]
fn a_shell_in_the_worktree() {
    let dir = Dir::new("shell");
    let mut app = app(&dir);
    let shell = dir.path("shell");
    std::fs::write(&shell, "#!/bin/sh\npwd -P >\"$(dirname \"$0\")/shell.cwd\"\nkill -KILL $$\n").unwrap();
    std::fs::set_permissions(&shell, std::fs::Permissions::from_mode(0o755)).unwrap();
    app.tools.shell = Some(shell.display().to_string());
    press(&mut app, &format!("{ON_813}w"));
    assert!(matches!(&app.dialog, Some(Dialog::Session { need: NeedsWorktree::Shell, .. })));
    assert!(app.handover.is_none(), "not before the warning is confirmed");
    press(&mut app, "\x1b");
    assert!(app.dialog.is_none() && app.handover.is_none(), "Cancel opens nothing");
    press(&mut app, "w\n");
    let program = &app.handover.as_ref().unwrap().program;
    assert_eq!(program.argv, [shell.display().to_string()]);
    let mut screen = TestScreen::new();
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Signaled(9));
    assert_eq!(dir.read("shell.cwd").trim(), dir.path("worktree").display().to_string());
    assert_eq!(message(&app), "Back from the shell: signal 9 ended it");
    assert!(frame.contains("Back from the shell: signal 9 ended it"), "{frame}");
    // A program that can't start: the dashboard comes back too.
    app.tools.shell = Some(dir.path("no-such-shell").display().to_string());
    press(&mut app, "w\n");
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert!(matches!(outcome, Outcome::Failed(_)));
    assert!(frame.contains("Could not run the shell: cannot run"), "{frame}");
}

/// `e`: only from the Findings tab, on the selected finding: `$EDITOR +<line> <file>` in the review worktree.
#[test]
fn edit_the_selected_finding() {
    let dir = Dir::new("editor");
    let mut app = app(&dir);
    let editor = dir.fake("editor", 0, false);
    app.tools.editor = Some(format!("{} --wait", actions::shell_quote(&editor.display().to_string())));
    press(&mut app, &format!("{ON_813}e"));
    assert!(app.handover.is_none());
    assert!(message(&app).starts_with("e opens the selected finding"), "{}", message(&app));
    // The Findings tab, the detail focused, the second finding: F127 docs/export.md:282.
    press(&mut app, "3\tj");
    assert_eq!(app.selected_finding().unwrap().id.as_deref(), Some("F127"));
    // docs/export.md, a symlink to a file outside the worktree: not opened. Then a folder that is a symlink out of it.
    let outside = dir.path("outside");
    std::fs::create_dir_all(dir.path("worktree")).unwrap();
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("export.md"), "yours").unwrap();
    std::os::unix::fs::symlink(&outside, dir.path("worktree/docs")).unwrap();
    press(&mut app, "e");
    assert!(app.handover.is_none());
    assert!(
        message(&app).starts_with("Not opened: docs/export.md leads out of the review worktree"),
        "{}",
        message(&app)
    );
    std::fs::remove_file(dir.path("worktree/docs")).unwrap();
    std::fs::create_dir_all(dir.path("worktree/docs")).unwrap();
    std::os::unix::fs::symlink(outside.join("export.md"), dir.path("worktree/docs/export.md")).unwrap();
    press(&mut app, "e");
    assert!(app.handover.is_none());
    assert!(
        message(&app).starts_with("Not opened: docs/export.md leads out of the review worktree"),
        "{}",
        message(&app)
    );
    std::fs::remove_file(dir.path("worktree/docs/export.md")).unwrap();
    std::fs::write(dir.path("worktree/docs/export.md"), "the PR's").unwrap();
    press(&mut app, "e");
    let mut screen = TestScreen::new();
    let (outcome, _) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(0));
    let file = dir.path("worktree/docs/export.md");
    assert_eq!(dir.read("editor.out.args"), format!("--wait\n+282\n{}\n", file.display()));
    assert_eq!(dir.read("editor.out.cwd").trim(), dir.path("worktree").display().to_string());
    assert_eq!(message(&app), format!("Back from the editor · {}", actions_app::EDITOR_NOTE));
    // enter opens it too.
    press(&mut app, "\n");
    assert!(app.handover.is_some());
}

/// A fake CLI for `delta`: prints a diff for `delta <url> --color`, or fails as the CLI does without a round.
fn delta_cli(dir: &Dir, fail: bool) -> Source {
    let script = dir.path(if fail { "cli-fail" } else { "cli" });
    let body = if fail {
        "echo 'Error: no round of acme/widgets#813 was posted from this machine: nothing to compare with' >&2; exit 1"
    } else {
        // A hunk of a Latin-1 file: bytes that are no UTF-8.
        "[ \"$1 $3\" = 'delta --color' ] || exit 9; printf 'Delta of %s\\n+new line\\n+caf\\351 cr\\350me\\n' \"$2\""
    };
    std::fs::write(&script, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    Source::Cli(vec![script.display().to_string()])
}

/// `d`: `gh pr-review delta <url> --color`, then `$PAGER` reading it; a delta the CLI can't give is a message.
#[test]
fn the_delta_in_the_pager() {
    let dir = Dir::new("delta");
    let mut app = app(&dir);
    let pager = dir.fake("pager", 0, true);
    app.tools.pager = Some(actions::shell_quote(&pager.display().to_string()));
    press(&mut app, &format!("{ON_813}d"));
    assert!(matches!(app.dialog, Some(Dialog::Working { .. })));
    pump(&mut app, &delta_cli(&dir, false), |a| a.handover.is_some() || a.message.is_some());
    assert!(app.handover.is_some(), "{}", message(&app));
    // The delta waits in a private file, read by the pager as its stdin, and removed after.
    let spool = app.handover.as_ref().unwrap().program.stdin_file.clone().expect("the delta's file");
    assert_eq!(std::fs::metadata(&spool).unwrap().permissions().mode() & 0o777, 0o600);
    let mut screen = TestScreen::new();
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(0));
    let mut want = format!("Delta of {URL_813}\n+new line\n").into_bytes();
    want.extend_from_slice(b"+caf\xe9 cr\xe8me\n");
    assert_eq!(std::fs::read(dir.path("pager.out.stdin")).unwrap(), want, "the bytes as git printed them");
    assert!(frame.contains("Back from the pager"), "{frame}");
    assert!(!spool.exists(), "the delta's file is removed");

    press(&mut app, "d");
    pump(&mut app, &delta_cli(&dir, true), |a| a.dialog.is_none());
    assert!(app.handover.is_none());
    assert_eq!(
        message(&app),
        "No delta: no round of acme/widgets#813 was posted from this machine: nothing to compare with"
    );
    // Without a round, nothing to ask.
    press(&mut app, "gg");
    let mut app2 = self::app(&dir);
    // infra#57: the third group's first row.
    press(&mut app2, "]]d");
    assert!(app2.effects.is_empty() && message(&app2).ends_with("has no round yet: no delta"));
}

/// `o`: the browser by platform, detached; `y`: OSC 52, the clipboard command found on PATH, and a toast.
#[test]
fn browser_and_clipboard() {
    let dir = Dir::new("open");
    let mut app = app(&dir);
    press(&mut app, &format!("{ON_813}o"));
    let Some(Effect::Detached(d)) = app.effects.pop() else { panic!("{:?}", app.effects) };
    assert_eq!((d.argv, d.stdin), (vec!["xdg-open".to_string(), URL_813.into()], None));
    app.tools.os = "macos".into();
    press(&mut app, "o");
    let Some(Effect::Detached(d)) = app.effects.pop() else { panic!() };
    assert_eq!(d.argv, ["open", URL_813]);

    // No clipboard command on PATH: OSC 52 only.
    app.tools.path = Some(dir.path("bin").into_os_string());
    press(&mut app, "y");
    assert!(app.effects.is_empty());
    assert_eq!(app.alerts.pop().unwrap(), actions::osc52(URL_813));
    let toast = &app.toasts.last().unwrap().toast;
    assert_eq!((toast.text.as_str(), toast.level), (format!("Copied {URL_813}").as_str(), Level::Good));
    // pbcopy on PATH: it gets the URL on stdin.
    std::fs::create_dir_all(dir.path("bin")).unwrap();
    let out = dir.path("copied");
    std::fs::write(
        dir.path("bin/pbcopy"),
        format!("#!/bin/sh\ncat >'{}'\n", out.display().to_string().replace('\'', r"'\''")),
    )
    .unwrap();
    std::fs::set_permissions(dir.path("bin/pbcopy"), std::fs::Permissions::from_mode(0o755)).unwrap();
    press(&mut app, "y");
    let Some(Effect::Detached(d)) = app.effects.pop() else { panic!() };
    assert_eq!((d.argv.as_slice(), d.stdin.as_deref()), (["pbcopy".to_string()].as_slice(), Some(URL_813)));
    let pbcopy = dir.path("bin/pbcopy").display().to_string();
    cli::run_detached(&[pbcopy], d.stdin.as_deref()).unwrap();
    assert_eq!(std::fs::read_to_string(&out).unwrap(), URL_813);
    assert!(cli::run_detached(&["false".into()], None).unwrap_err().contains("exited with code 1"));
}

/// Runs the app's ignore-list requests as the worker does, and feeds it the answers; the other effects stay.
fn run_ignore(app: &mut App) {
    let effects = std::mem::take(&mut app.effects);
    for effect in effects {
        match effect {
            Effect::Ignore(req) => {
                let result = actions_app::ignore_work(&req);
                app.on_worker(WorkerMsg::Ignore { id: req.id, op: req.op, result });
            }
            other => app.effects.push(other),
        }
    }
}

/// `x`: a confirm, then the key in the config's ignore list (the rest of the file as it was) and a refresh;
/// `:unmute` lists the entries and removes the chosen one. The file is read and written by the worker, not by the key.
#[test]
fn mute_and_unmute() {
    let dir = Dir::new("mute");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, "{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\"]\n}\n").unwrap();
    press(&mut app, &format!("{ON_813}x"));
    assert!(matches!(&app.dialog, Some(Dialog::Mute { key, .. }) if key == KEY_813));
    press(&mut app, "\x1b");
    assert!(app.dialog.is_none() && !std::fs::read_to_string(&config).unwrap().contains(KEY_813));
    press(&mut app, "x\n");
    // The key handler only asks the worker: the file is as it was, and no refresh yet.
    assert!(matches!(app.effects.last(), Some(Effect::Ignore(_))));
    assert!(!std::fs::read_to_string(&config).unwrap().contains(KEY_813));
    run_ignore(&mut app);
    assert_eq!(
        std::fs::read_to_string(&config).unwrap(),
        format!("{{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\", \"{KEY_813}\"]\n}}\n")
    );
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));
    assert!(message(&app).starts_with("Muted widgets#813"), "{}", message(&app));
    // The refresh answers. Again: no duplicate, and no refresh (nothing changed).
    app.effects.clear();
    app.on_worker(WorkerMsg::Status { cached: false, result: fixtures().status(false) });
    app.effects.clear();
    press(&mut app, "x\n");
    run_ignore(&mut app);
    assert_eq!(message(&app), format!("{KEY_813} is in the ignore list already"));
    assert!(app.effects.is_empty(), "{:?}", app.effects);

    press(&mut app, ":unmute\n");
    assert!(matches!(app.dialog, Some(Dialog::Working { .. })), "the list is read behind a dialog");
    assert_eq!(app.mode, Mode::Normal);
    run_ignore(&mut app);
    assert!(app.dialog.is_none());
    assert_eq!(app.mode, Mode::Unmute);
    assert_eq!(app.unmute_entries, ["acme/legacy", KEY_813]);
    press(&mut app, "j\n");
    assert_eq!(app.mode, Mode::Normal);
    run_ignore(&mut app);
    assert_eq!(
        std::fs::read_to_string(&config).unwrap(),
        "{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\"]\n}\n"
    );
    assert!(message(&app).starts_with(&format!("Unmuted {KEY_813}")), "{}", message(&app));
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));

    // A config that is not JSON: refused, left as it is, and no refresh.
    app.effects.clear();
    std::fs::write(&config, "{ roots: [] }").unwrap();
    press(&mut app, "x\n");
    run_ignore(&mut app);
    assert!(message(&app).contains("is not valid JSON"), "{}", message(&app));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), "{ roots: [] }");
    assert!(app.effects.is_empty(), "a refresh after a failed edit: {:?}", app.effects);
}

/// Runs the app's hold edits as the worker does, and feeds it the answers; the other effects stay.
fn run_organize(app: &mut App) {
    let effects = std::mem::take(&mut app.effects);
    for effect in effects {
        match effect {
            Effect::Organize(req) => {
                let (result, lanes) = gh_pr_review_dash::organize_app::organize_work(&req);
                app.on_worker(WorkerMsg::Organize { id: req.id, op: req.op, result, lanes });
            }
            Effect::Lanes(req) => {
                let result = gh_pr_review_dash::organize_app::lanes_work(&req);
                app.on_worker(WorkerMsg::Lanes { id: req.id, result });
            }
            other => app.effects.push(other),
        }
    }
}

/// `H`: a note's input, then the PR in the config's `hold` (the rest of the file byte for byte) and a refresh; on the
/// held PR, off hold; on a PR held through its lane, a confirm, then the lane off hold. The worker edits the file, not
/// the key.
#[test]
fn hold_and_unhold() {
    let dir = Dir::new("hold");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    let head = "{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\"],\n  \"lanes\": [\n    {\"name\": \"Docs\", \
                \"prs\": [\"github.com/acme/docs#142\"]";
    let lane_hold = ", \"hold\": {\"note\": \"after the Q1 freeze\", \"since\": \"2026-11-20\"}";
    let before = format!("{head}{lane_hold}}}\n  ]\n}}\n");
    std::fs::write(&config, &before).unwrap();

    // esc: nothing asked.
    press(&mut app, &format!("{ON_813}H"));
    assert_eq!(app.mode, Mode::Hold);
    press(&mut app, "later\x1b");
    assert!(app.mode == Mode::Normal && app.hold_input.is_none() && app.effects.is_empty());
    press(&mut app, "Hafter the migration\n");
    assert_eq!(app.mode, Mode::Normal);
    assert!(matches!(app.effects.last(), Some(Effect::Organize(_))));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), before, "the key only asks the worker");
    run_organize(&mut app);
    let today = gh_pr_review_dash::organize::today();
    let held = format!(
        "{head}{lane_hold}}}\n  ],\n  \"hold\": [\n    {{\"pr\": \"{KEY_813}\", \"note\": \"after the migration\", \
         \"since\": \"{today}\"}}\n  ]\n}}\n"
    );
    assert_eq!(std::fs::read_to_string(&config).unwrap(), held);
    assert_eq!(message(&app), format!("On hold: {KEY_813} (H takes it off hold)"));
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));

    // The refresh lists it held, in ON HOLD: H takes it off hold, without a question.
    app.effects.clear();
    let mut status = app.status.clone().unwrap();
    status.prs.iter_mut().find(|p| p.key == KEY_813).unwrap().hold =
        Some(Hold { note: Some("after the migration".into()), since: Some(today.clone()), lane: None });
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
    assert_eq!(app.selected.as_deref(), Some(KEY_813), "the selection follows it to ON HOLD");
    press(&mut app, "H");
    assert!(app.dialog.is_none() && app.mode == Mode::Normal);
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), format!("{head}{lane_hold}}}\n  ],\n  \"hold\": []\n}}\n"));
    assert_eq!(message(&app), format!("Off hold: {KEY_813} (H puts it back)"));
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));

    // docs#142, held through its lane: a confirm, then the lane off hold.
    app.on_worker(WorkerMsg::Status { cached: false, result: fixtures().status(false) });
    app.effects.clear();
    press(&mut app, "G");
    assert_eq!(app.selected.as_deref(), Some("github.com/acme/docs#142"));
    press(&mut app, "H");
    assert!(matches!(&app.dialog, Some(Dialog::LaneUnhold { lane, .. }) if lane == "Docs"));
    press(&mut app, "\x1b");
    assert!(app.dialog.is_none() && app.effects.is_empty());
    press(&mut app, "H\n");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), format!("{head}}}\n  ],\n  \"hold\": []\n}}\n"));
    assert_eq!(message(&app), "Lane Docs off hold");
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));

    // A config that is not JSON: refused, left as it is, and no refresh.
    app.effects.clear();
    std::fs::write(&config, "{ roots: [] }").unwrap();
    press(&mut app, "ggH\n");
    run_organize(&mut app);
    assert!(message(&app).starts_with("Could not put api#504 on hold: "), "{}", message(&app));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), "{ roots: [] }");
    assert!(app.effects.is_empty(), "a refresh after a failed edit: {:?}", app.effects);
}

/// `q` right after a hold's enter waits for the edit: the dashboard quits once it is written; when it fails, it stays,
/// with the error.
#[test]
fn a_quit_waits_for_the_hold() {
    let dir = Dir::new("hold-quit");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, "{}\n").unwrap();
    press(&mut app, "Hlater\nq");
    assert!(app.should_quit && !app.quitting(), "not while the hold is being written");
    assert_eq!(message(&app), "Saving the config…: quits once it is saved");
    run_organize(&mut app);
    assert!(app.quitting());
    assert!(std::fs::read_to_string(&config).unwrap().contains("\"note\": \"later\""));

    let mut app = self::app(&dir);
    std::fs::write(&config, "{ roots: [] }").unwrap();
    press(&mut app, "Hlater\nq");
    assert!(!app.quitting());
    run_organize(&mut app);
    assert!(!app.should_quit && !app.quitting(), "a failed hold keeps the dashboard open");
    assert!(message(&app).starts_with("Could not put api#504 on hold: "), "{}", message(&app));
}

/// The acknowledgments `dash-turns-seen.json` would hold after the PRs `keys` were opened as they are listed now.
fn saved_reads(app: &App, keys: &[&str]) -> TurnReads {
    let status = app.status.as_ref().unwrap();
    let seen = keys
        .iter()
        .map(|key| {
            let pr = status.find(key).unwrap();
            let account = pr.account.as_deref().unwrap_or("").to_ascii_lowercase();
            (format!("{} {account}", key.to_ascii_lowercase()), turn_reads::event(pr).unwrap())
        })
        .collect();
    TurnReads::new(Some(seen))
}

/// The status as a refresh reads it after `edit` (the CLI's answer), through the refresh handler.
fn refresh_with(app: &mut App, edit: impl FnOnce(&mut gh_pr_review_dash::model::Status)) {
    let mut status = app.status.clone().unwrap();
    edit(&mut status);
    app.effects.clear();
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
}

fn set_hold(status: &mut gh_pr_review_dash::model::Status, key: &str, hold: Option<Hold>) {
    status.prs.iter_mut().find(|p| p.key == key).unwrap().hold = hold;
}

/// The PR asked for again (on the same commit: its turn's event unchanged): a new since for its NOW stage.
fn ask_again(status: &mut gh_pr_review_dash::model::Status, key: &str, since: &str) {
    let pr = status.prs.iter_mut().find(|p| p.key == key).unwrap();
    pr.next = Some(Next {
        stage: Stage::Now,
        action: Some("review".into()),
        text: "Review again".into(),
        since: Some(since.into()),
    });
}

fn unread(app: &App, key: &str) -> bool {
    app.turn_reads.unread(app.status.as_ref().unwrap().find(key).unwrap())
}

const API_504: &str = "github.com/acme/api#504";

/// A read PR put on hold, then off hold, through `H` and the refreshes: never unread, its next action unchanged. Then
/// asked again while held: unread.
#[test]
fn a_read_pr_held_and_resumed_stays_read() {
    let dir = Dir::new("hold-reads");
    let mut app = app(&dir);
    std::fs::write(dir.path("config.json"), "{}\n").unwrap();
    let today = gh_pr_review_dash::organize::today();
    app.turn_reads = saved_reads(&app, &[API_504]);
    refresh_with(&mut app, |_| {});
    assert!(!unread(&app, API_504));

    press(&mut app, "H\n");
    run_organize(&mut app);
    let held = Hold { note: None, since: Some(today.clone()), lane: None };
    refresh_with(&mut app, |s| set_hold(s, API_504, Some(held.clone())));
    assert!(!unread(&app, API_504), "held, nothing new");
    assert_eq!(app.selected.as_deref(), Some(API_504));
    press(&mut app, "H");
    run_organize(&mut app);
    refresh_with(&mut app, |s| set_hold(s, API_504, None));
    assert!(!unread(&app, API_504), "off hold, nothing new");

    refresh_with(&mut app, |s| {
        set_hold(s, API_504, Some(held));
        ask_again(s, API_504, &format!("{today}T09:00:00Z"));
    });
    assert!(unread(&app, API_504), "asked again while held");
}

/// As the CLI dates and keys a review request: `review` since the request, my turn's event the request on the head. A
/// second request on the same head, then a push on the standing request, each bring the dot back; a hold and its end,
/// neither changed, don't.
#[test]
fn a_new_request_or_a_new_head_is_news_a_hold_is_not() {
    let dir = Dir::new("request-reads");
    let mut app = app(&dir);
    let request = |s: &mut gh_pr_review_dash::model::Status, since: &str, head: &str| {
        ask_again(s, API_504, since);
        let pr = s.prs.iter_mut().find(|p| p.key == API_504).unwrap();
        pr.turn.who = gh_pr_review_dash::model::Who::Me;
        pr.turn.event = Some(format!("[\"request\",\"{head}\"]"));
    };
    refresh_with(&mut app, |s| request(s, "2026-11-20T08:00:00Z", "a"));
    app.turn_reads = saved_reads(&app, &[API_504]);
    refresh_with(&mut app, |_| {});
    assert!(!unread(&app, API_504));
    let open = |app: &mut App| {
        let pr = app.status.as_ref().unwrap().find(API_504).unwrap().clone();
        app.turn_reads.mark(&pr, &turn_reads::event(&pr).unwrap());
    };

    refresh_with(&mut app, |s| request(s, "2026-11-26T08:00:00Z", "a"));
    assert!(unread(&app, API_504), "asked again on the same head");
    open(&mut app);
    refresh_with(&mut app, |s| request(s, "2026-11-26T08:00:00Z", "b"));
    assert!(unread(&app, API_504), "a push on the standing request");
    open(&mut app);

    let held = Hold { note: None, since: Some("2026-11-27".into()), lane: None };
    refresh_with(&mut app, |s| set_hold(s, API_504, Some(held)));
    assert!(!unread(&app, API_504), "held");
    refresh_with(&mut app, |s| set_hold(s, API_504, None));
    assert!(!unread(&app, API_504), "off hold");
}

/// A PR asked again while held, opened then, and taken off hold: read.
#[test]
fn opened_while_held_stays_read_off_hold() {
    let dir = Dir::new("hold-opened");
    let mut app = app(&dir);
    app.turn_reads = saved_reads(&app, &[API_504]);
    let held = Hold { note: None, since: Some("2026-11-20".into()), lane: None };
    refresh_with(&mut app, |s| {
        set_hold(s, API_504, Some(held));
        ask_again(s, API_504, "2026-11-26T08:00:00Z");
    });
    assert!(unread(&app, API_504));
    let opened = app.status.as_ref().unwrap().find(API_504).unwrap().clone();
    app.turn_reads.mark(&opened, &turn_reads::event(&opened).unwrap());
    refresh_with(&mut app, |s| set_hold(s, API_504, None));
    assert!(!unread(&app, API_504));
}

/// A lane taken off hold outside the dashboard (`gh pr-review lane unhold`), seen by a refresh: its PR asked again on
/// the same commit while held, never opened, stays unread; the one opened stays read.
#[test]
fn a_lane_resumed_elsewhere_keeps_what_was_unread() {
    let dir = Dir::new("lane-reads");
    let mut app = app(&dir);
    let (asked_again, read) = ("github.com/acme/docs#142", API_504);
    let lane = || Some(Hold { note: Some("Q1".into()), since: Some("2026-11-20".into()), lane: Some("Docs".into()) });
    refresh_with(&mut app, |s| {
        set_hold(s, asked_again, lane());
        set_hold(s, read, lane());
        ask_again(s, asked_again, "2026-11-20T08:00:00Z");
    });
    app.turn_reads = saved_reads(&app, &[asked_again, read]);
    refresh_with(&mut app, |s| {
        ask_again(s, asked_again, "2026-11-26T08:00:00Z");
        ask_again(s, read, "2026-11-26T09:00:00Z");
    });
    let opened = app.status.as_ref().unwrap().find(read).unwrap().clone();
    app.turn_reads.mark(&opened, &turn_reads::event(&opened).unwrap());
    assert!(unread(&app, asked_again) && !unread(&app, read));
    refresh_with(&mut app, |s| {
        set_hold(s, asked_again, None);
        set_hold(s, read, None);
    });
    assert!(unread(&app, asked_again), "asked again while held, never opened: still unread");
    assert!(!unread(&app, read), "opened while held: read");
}

/// `H` on a read PR while a refresh is on its way: its answer (from before the hold), then the one after the edit.
/// No dot at any point.
#[test]
fn a_refresh_in_flight_over_h_lights_nothing() {
    let dir = Dir::new("hold-race");
    let mut app = app(&dir);
    std::fs::write(dir.path("config.json"), "{}\n").unwrap();
    app.turn_reads = saved_reads(&app, &[API_504]);
    refresh_with(&mut app, |_| {});
    let before = app.status.clone().unwrap();
    press(&mut app, "H\n");
    run_organize(&mut app);
    assert!(!unread(&app, API_504));
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(before) });
    assert!(!unread(&app, API_504), "the older answer");
    let held = Hold { note: None, since: Some(gh_pr_review_dash::organize::today()), lane: None };
    refresh_with(&mut app, |s| set_hold(s, API_504, Some(held)));
    assert!(!unread(&app, API_504), "the answer after the edit");
}

/// With `--fixtures`, `H` saves nothing (the list is read from files): no edit, no config written, the status line says
/// so; nothing to wait for on quit.
#[test]
fn h_with_fixtures_saves_nothing() {
    let dir = Dir::new("hold-fixtures");
    let mut app = app(&dir);
    app.fixtures = true;
    let config = dir.path("config.json");
    std::fs::write(&config, "{}\n").unwrap();
    press(&mut app, "Hlater\n");
    assert!(!app.effects.iter().any(|e| matches!(e, Effect::Organize(_))));
    assert_eq!(message(&app), "fixtures: holds and lanes aren't saved");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), "{}\n");
    press(&mut app, "q");
    assert!(app.quitting(), "nothing to wait for");
}

/// With `--fixtures`, `L` and `:lanes` don't open (nothing they chose would be saved), and say so; `H` on a lane's
/// header saves nothing either. No config written, nothing to wait for on quit.
#[test]
fn lanes_with_fixtures_save_nothing() {
    let dir = Dir::new("lanes-fixtures");
    let mut app = app(&dir);
    app.fixtures = true;
    let config = dir.path("config.json");
    std::fs::write(&config, "{}\n").unwrap();
    press(&mut app, &format!("{ON_813}L"));
    assert!(app.mode == Mode::Normal && app.lane_pick.is_none());
    assert_eq!(message(&app), "fixtures: holds and lanes aren't saved");
    app.message = None;
    press(&mut app, ":lanes\n");
    assert!(app.mode == Mode::Normal && app.lanes_edit.is_none());
    assert_eq!(message(&app), "fixtures: holds and lanes aren't saved");
    app.message = None;
    press(&mut app, "vgg]Hlater\n");
    assert_eq!(message(&app), "fixtures: holds and lanes aren't saved");
    assert!(!app.effects.iter().any(|e| matches!(e, Effect::Organize(_))));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), "{}\n");
    press(&mut app, "q");
    assert!(app.quitting(), "nothing to wait for");
}

/// An older CLI, whose status has no `lanes` (it knows no holds): `H` writes nothing and says to update it.
#[test]
fn h_with_an_older_cli_says_to_update_it() {
    let dir = Dir::new("hold-old-cli");
    let mut app = app(&dir);
    let mut status = app.status.clone().unwrap();
    status.lanes = None;
    for pr in &mut status.prs {
        pr.hold = None;
    }
    app.set_status(status);
    press(&mut app, "H");
    assert_eq!(app.mode, Mode::Normal);
    assert!(app.effects.is_empty() && app.hold_input.is_none());
    assert!(message(&app).contains("update it"), "{}", message(&app));
    assert!(!dir.path("config.json").exists());
    // L and :lanes too: they would set lanes it does not list.
    press(&mut app, &format!("{ON_813}L"));
    assert!(app.mode == Mode::Normal && app.lane_pick.is_none() && app.effects.is_empty());
    assert!(message(&app).contains("update it"), "{}", message(&app));
    app.message = None;
    press(&mut app, ":lanes\n");
    assert!(app.mode == Mode::Normal && app.lanes_edit.is_none() && app.effects.is_empty());
    assert!(message(&app).contains("update it"), "{}", message(&app));
    assert!(!dir.path("config.json").exists());
}

/// `q` right after `L`'s enter waits for the edit, as after a hold's: the dashboard quits once the lane is written; a
/// failed edit keeps it open, with the error.
#[test]
fn a_quit_waits_for_a_lane_edit() {
    let dir = Dir::new("lane-quit");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, "{\"lanes\": [{\"name\": \"Proxy\", \"prs\": []}]}\n").unwrap();
    press(&mut app, &format!("{ON_813}Lprox\nq"));
    assert!(app.should_quit && !app.quitting(), "not while the lane is being written");
    assert_eq!(message(&app), "Saving the config…: quits once it is saved");
    run_organize(&mut app);
    assert!(app.quitting());
    assert!(std::fs::read_to_string(&config).unwrap().contains(&format!("\"prs\": [\"{KEY_813}\"]")));

    let mut app = self::app(&dir);
    std::fs::write(&config, "{ roots: [] }").unwrap();
    press(&mut app, &format!("{ON_813}Lprox\nq"));
    assert!(!app.quitting());
    run_organize(&mut app);
    assert!(!app.should_quit && !app.quitting(), "a failed edit keeps the dashboard open");
    assert!(message(&app).starts_with("Could not move widgets#813 to the lane Proxy: "), "{}", message(&app));
}

/// The left button down on the line of the screen that holds `from`, moved to the one that holds `to` (the screen drawn
/// again after each event, as the event loop does), then up there. The screen at the end of the drag.
fn drag(app: &mut App, screen: &mut TestScreen, from: &str, to: &str) -> String {
    drag_via(app, screen, from, &[], to)
}

/// The same, through the lines that hold `via` first, each found on the screen as drawn after the last move.
fn drag_via(app: &mut App, screen: &mut TestScreen, from: &str, via: &[&str], to: &str) -> String {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    let frame = screen.draw(app);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, from)));
    let mut y = 0;
    for needle in via.iter().chain([&to]) {
        let frame = screen.draw(app);
        y = line_of(&frame, needle);
        app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), y));
    }
    // Drawn again before the release, as the loop does between two reads: the pointer stays.
    let during = screen.draw(app);
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), y));
    screen.draw(app);
    during
}

/// The screen row of the first line that holds `needle`.
fn line_of(frame: &str, needle: &str) -> u16 {
    let y = frame.lines().position(|l| l.contains(needle)).unwrap_or_else(|| panic!("no {needle:?} in\n{frame}"));
    y as u16
}

/// In the lane view, widgets#813 dragged onto Proxy's header, then onto a row of NO LANE: each the edit `L` makes,
/// through the worker, the rest of the file byte for byte (as `lanes_through_the_worker`), then a refresh. While it is
/// dragged, its row is marked and a line under the target's header says so. By repository, the mouse is the
/// terminal's: a drag moves nothing. One edit at a time; a lane deleted since the status was read is not made again.
#[test]
fn dragging_a_pr_to_a_lane() {
    let dir = Dir::new("lane-drag");
    let mut app = app(&dir);
    let mut screen = TestScreen::new();
    let config = dir.path("config.json");
    let head = "{\n  \"roots\": [\"~/repos\"],\n  \"lanes\": [\n";
    let tail = "\n  ],\n  \"dash\": {\"refresh_minutes\": 5}\n}\n";
    let we = |prs: &str| format!(r#"    {{"name": "Widget export", "prs": [{prs}]}}"#);
    let audit = r#"    {"name": "Audit log", "prs": ["github.com/acme/api#512", "github.com/acme/api#486"]}"#;
    let docs = r#"    {"name": "Docs", "prs": ["github.com/acme/docs#142"], "hold": {"note": "after the Q1 freeze", "since": "2026-11-20"}}"#;
    let proxy = |prs: &str| format!(r#"    {{"name": "Proxy", "prs": [{prs}]}}"#);
    let file = |lanes: &[&str]| format!("{head}{}{tail}", lanes.join(",\n"));
    let both = r#""github.com/acme/widgets#813", "github.com/acme/widgets#823""#;
    std::fs::write(&config, file(&[&we(both), audit, docs, &proxy("")])).unwrap();
    let k813 = r#""github.com/acme/widgets#813""#;
    let k823 = r#""github.com/acme/widgets#823""#;

    // By repository: no capture, nothing dragged.
    drag(&mut app, &mut screen, "#813 Run", "#504 Review");
    assert!(app.effects.is_empty() && app.mouse.drag.is_none());

    press(&mut app, "v");
    assert!(app.mouse_capture());
    let during = drag(&mut app, &mut screen, "widgets #813", "Proxy ");
    let lines: Vec<&str> = during.lines().collect();
    let at = lines.iter().position(|l| l.contains("Proxy ")).unwrap();
    assert!(lines[at + 1].contains("↳ move widgets#813 here"), "{during}");
    assert!(lines.iter().any(|l| l.contains("≡ ") && l.contains("#813")), "the dragged row marked: {during}");
    assert!(during.contains("release move widgets#813 to Proxy"), "{during}");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, docs, &proxy(k813)]));
    assert_eq!(message(&app), format!("{KEY_813}: Widget export → Proxy"));
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));
    assert_eq!(app.selected.as_deref(), Some(KEY_813), "the dragged PR selected");

    // Onto a row of NO LANE: out of its lane. (The status, read from the fixtures, still has it in Widget export.)
    app.effects.clear();
    drag(&mut app, &mut screen, "widgets #813", "api     #504");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, docs, &proxy("")]));
    assert_eq!(message(&app), format!("{KEY_813}: out of Proxy"));

    // Onto ON HOLD's header: refused (Audit log and NO LANE folded, for room); onto its own lane: nothing.
    app.effects.clear();
    app.message = None;
    press(&mut app, "gg]z]]z");
    drag(&mut app, &mut screen, "widgets #813", "ON HOLD");
    assert!(app.effects.is_empty());
    assert_eq!(message(&app), "Drop it on a lane or NO LANE (H puts a PR on hold)");
    // Over Proxy, then ON HOLD: the frame drawn then takes the marker from under Proxy, and Docs' header comes under
    // the pointer, which did not move: the release is on ON HOLD, as seen, not on Docs.
    app.message = None;
    let during = drag_via(&mut app, &mut screen, "widgets #813", &["Proxy "], "ON HOLD");
    assert!(during.contains("release widgets#813 on a lane or NO LANE"), "{during}");
    assert!(app.effects.is_empty(), "{:?}", app.effects);
    assert_eq!(message(&app), "Drop it on a lane or NO LANE (H puts a PR on hold)");
    app.message = None;
    drag(&mut app, &mut screen, "widgets #813", "widgets #823");
    assert!(app.effects.is_empty() && app.message.is_none());
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, docs, &proxy("")]));

    // One edit at a time: a drop before the last one's answer is refused, and says so.
    drag(&mut app, &mut screen, "widgets #813", "Proxy ");
    drag(&mut app, &mut screen, "widgets #813", "NO LANE");
    assert_eq!(message(&app), "Saving the config…: one edit at a time");
    assert_eq!(app.effects.iter().filter(|e| matches!(e, Effect::Organize(_))).count(), 1);
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, docs, &proxy(k813)]));

    // A lane deleted since the status was read: refused, not made again under its old name.
    app.effects.clear();
    std::fs::write(&config, file(&[&we(both), audit, docs])).unwrap();
    drag(&mut app, &mut screen, "widgets #813", "Proxy ");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(both), audit, docs]));
    let m = message(&app);
    assert_eq!(m, "Could not move widgets#813 to the lane Proxy: no lane Proxy: it was renamed or deleted");
}

/// A refresh between the last frame and the release (one batch of events, no frame between): the drop is on what the
/// frame showed under the pointer, Proxy's header, not on the row now at its index (NO LANE's header, a row above it
/// gone); a PR's row, in the lane it was shown in.
#[test]
fn a_refresh_before_the_release_does_not_redirect_the_drop() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use gh_pr_review_dash::organize::Op;
    let dir = Dir::new("lane-drag-refresh");
    let mut app = app(&dir);
    let mut screen = TestScreen::new();
    std::fs::write(dir.path("config.json"), "{\"lanes\": [{\"name\": \"Proxy\", \"prs\": []}]}\n").unwrap();
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    press(&mut app, "v");
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), line_of(&frame, "api     #512")));
    let frame = screen.draw(&mut app);
    let proxy = line_of(&frame, "Proxy ");
    // The status read again: api#486 (in Audit log, above Proxy) gone, the rows rebuilt; no frame yet.
    let mut status = app.status.clone().unwrap();
    status.prs.retain(|p| !p.key.ends_with("#486"));
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
    app.effects.clear();
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), proxy));
    let ops: Vec<Op> = app
        .effects
        .iter()
        .filter_map(|e| match e {
            Effect::Organize(req) => Some(req.op.clone()),
            _ => None,
        })
        .collect();
    let prs = vec![KEY_813.to_string()];
    assert_eq!(ops, [Op::LaneSet { lane: "Proxy".into(), prs: prs.clone(), create: false }]);

    // A row, as it was shown: api#512 out of Audit log in the status read meanwhile, a drop on its line is still on
    // Audit log, where the frame showed it. (The first edit answered: one at a time.)
    run_organize(&mut app);
    app.effects.clear();
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), line_of(&frame, "Proxy ")));
    let frame = screen.draw(&mut app);
    let r512 = line_of(&frame, "api     #512");
    let mut status = app.status.clone().unwrap();
    status.prs.iter_mut().find(|p| p.key.ends_with("#512")).unwrap().lane = None;
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
    app.effects.clear();
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), r512));
    let op = app.effects.iter().find_map(|e| match e {
        Effect::Organize(req) => Some(req.op.clone()),
        _ => None,
    });
    assert_eq!(op, Some(Op::LaneSet { lane: "Audit log".into(), prs, create: false }));
}

/// Released on the marker under Proxy's header after a move onto NO LANE's (no frame between): the drop is on the
/// target the marker showed, Proxy, not on the drag's latest (NO LANE).
#[test]
fn a_drop_on_the_marker_is_on_the_target_it_showed() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use gh_pr_review_dash::organize::Op;
    let dir = Dir::new("lane-drag-marker");
    let mut app = app(&dir);
    let mut screen = TestScreen::new();
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    press(&mut app, "v");
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
    let frame = screen.draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), line_of(&frame, "Proxy ")));
    let frame = screen.draw(&mut app);
    let marker = line_of(&frame, "move widgets#813 here");
    assert_eq!(line_of(&frame, "NO LANE"), marker + 2, "a blank line above NO LANE");
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), marker + 2));
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), marker));
    let prs = vec![KEY_813.to_string()];
    assert_eq!(organize_ops(&app), [Op::LaneSet { lane: "Proxy".into(), prs, create: false }]);
}

/// The marker under a held lane's sub-header (ON HOLD, the lane view) starts where that lane's rows do.
#[test]
fn the_marker_under_a_held_lane_lines_up_with_its_rows() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let dir = Dir::new("lane-drag-held-marker");
    let mut app = app(&dir);
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    let draw = |app: &mut App| {
        app.size = (160, 45);
        let mut terminal = Terminal::new(TestBackend::new(160, 45)).unwrap();
        terminal.draw(|f| ui::draw(f, app)).unwrap();
        let buf = terminal.backend().buffer().clone();
        (0..45).map(|y| (0..160).map(|x| buf[(x, y)].symbol()).collect::<String>() + "\n").collect::<String>()
    };
    press(&mut app, "v");
    let frame = draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
    let frame = draw(&mut app);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), line_of(&frame, "Docs: after the Q1 freeze")));
    let frame = draw(&mut app);
    let column = |needle: &str| {
        let line = frame.lines().find(|l| l.contains(needle)).unwrap_or_else(|| panic!("{needle}\n{frame}"));
        line.chars().take_while(|c| *c == '│' || *c == ' ' || *c == '▌').count()
    };
    assert_eq!(column("move widgets#813 here"), column("docs    #142"), "{frame}");
}

/// A resize during a drag (wide to stacked): the release, where the last move left the pointer, is now over the
/// detail; the drag is cancelled, and says so, not dropped on the held lane Docs it showed before.
#[test]
fn a_resize_cancels_a_drag() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let dir = Dir::new("lane-drag-resize");
    let mut app = app(&dir);
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    let draw = |app: &mut App, w: u16, h: u16| {
        app.size = (w, h);
        let mut terminal = Terminal::new(TestBackend::new(w, h)).unwrap();
        terminal.draw(|f| ui::draw(f, app)).unwrap();
        let buf = terminal.backend().buffer().clone();
        (0..h).map(|y| (0..w).map(|x| buf[(x, y)].symbol()).collect::<String>() + "\n").collect::<String>()
    };
    press(&mut app, "v");
    let frame = draw(&mut app, 160, 45);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
    let frame = draw(&mut app, 160, 45);
    let docs = line_of(&frame, "Docs: after the Q1 freeze");
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), docs));
    assert!(app.mouse.drag.as_ref().is_some_and(|d| d.target.is_some()));
    draw(&mut app, 160, 45);
    let frame = draw(&mut app, 120, 40);
    assert!(!frame.lines().nth(docs as usize).unwrap().contains("Docs"), "the detail there now");
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), docs));
    assert!(organize_ops(&app).is_empty(), "{:?}", app.effects);
    assert!(app.mouse.drag.is_none());
    assert_eq!(message(&app), "The list moved: drag again");
}

/// The screen drawn at `w`×`h`, as text.
fn draw_at(app: &mut App, w: u16, h: u16) -> String {
    app.size = (w, h);
    let mut terminal = Terminal::new(TestBackend::new(w, h)).unwrap();
    terminal.draw(|f| ui::draw(f, app)).unwrap();
    let buf = terminal.backend().buffer().clone();
    (0..h).map(|y| (0..w).map(|x| buf[(x, y)].symbol()).collect::<String>() + "\n").collect()
}

/// A terminal resize and the release in one batch, no frame between: the resize ends the drag first (the event loop's
/// `App::resize`), and says so. A resize of the height only, drawn, then the release where the pointer stayed: the
/// resize event cancelled it too.
#[test]
fn a_resize_before_the_release_cancels_the_drag() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    for drawn in [false, true] {
        let dir = Dir::new("lane-drag-resize-batch");
        let mut app = app(&dir);
        press(&mut app, "v");
        let frame = draw_at(&mut app, 160, 45);
        app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
        let frame = draw_at(&mut app, 160, 45);
        let proxy = line_of(&frame, "Proxy ");
        app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), proxy));
        draw_at(&mut app, 160, 45);
        if drawn {
            app.resize(160, 40);
            let frame = draw_at(&mut app, 160, 40);
            assert_eq!(line_of(&frame, "Proxy "), proxy, "the same line: only the height changed");
        } else {
            app.resize(120, 40);
        }
        app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), proxy));
        assert!(organize_ops(&app).is_empty(), "drawn: {drawn}: {:?}", app.effects);
        assert!(app.mouse.drag.is_none());
        assert_eq!(message(&app), "The list moved: drag again", "drawn: {drawn}");
    }
}

/// The message line coming (an info) or going (its time up) during a drag changes the list's height, not its lines: the
/// drag goes on, and drops on the target drawn under the pointer.
#[test]
fn a_message_line_during_a_drag_does_not_cancel_it() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use gh_pr_review_dash::organize::Op;
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    for comes in [true, false] {
        let dir = Dir::new("lane-drag-message");
        let mut app = app(&dir);
        press(&mut app, "v");
        app.message = None;
        if !comes {
            app.info("Refreshed");
        }
        let frame = draw_at(&mut app, 160, 45);
        app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, "widgets #813")));
        let frame = draw_at(&mut app, 160, 45);
        let proxy = line_of(&frame, "Proxy ");
        app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), proxy));
        let before = app.mouse.list.as_ref().unwrap().0;
        if comes {
            app.info("Refreshed");
        } else {
            app.tick(Instant::now() + Duration::from_secs(60));
            assert!(app.message.is_none(), "its time up");
        }
        let frame = draw_at(&mut app, 160, 45);
        let after = app.mouse.list.as_ref().unwrap().0;
        assert_ne!(before.height, after.height, "comes: {comes}: the list's height changed");
        assert_eq!(line_of(&frame, "Proxy "), proxy);
        app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), proxy));
        let prs = vec![KEY_813.to_string()];
        assert_eq!(organize_ops(&app), [Op::LaneSet { lane: "Proxy".into(), prs, create: false }], "comes: {comes}");
    }
}

/// A job's toast drawn over the list's bottom right: a drop on its border is on nothing (the row under it is NO
/// LANE's, and would take the PR out of its lane).
#[test]
fn a_drop_on_a_toast_is_on_nothing() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    use gh_pr_review_dash::jobs::Toast;
    use gh_pr_review_dash::jobs_app::ToastMsg;
    let dir = Dir::new("lane-drag-toast");
    let mut app = app(&dir);
    let event = |kind, x, y| MouseEvent { kind, column: x, row: y, modifiers: KeyModifiers::NONE };
    press(&mut app, "v");
    let toast = Toast { text: "Round 3 posted · #823".into(), level: Level::Good };
    app.toasts.push(ToastMsg { toast, until: Instant::now() + Duration::from_secs(60), job: None });
    let frame = draw_at(&mut app, 80, 24);
    let t = app.mouse.toast.expect("a toast drawn");
    let (_, lines) = app.mouse.list.clone().unwrap();
    let under = &lines[usize::from(t.y - 3)];
    assert!(matches!(under, gh_pr_review_dash::mouse_app::Hit::Pr(_, GroupId::NoLane)), "{under:?}\n{frame}");
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), 10, line_of(&frame, "widgets #813")));
    draw_at(&mut app, 80, 24);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), t.x, t.y));
    draw_at(&mut app, 80, 24);
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), t.x, t.y));
    assert!(organize_ops(&app).is_empty(), "{:?}", app.effects);
    // Control: the same row left of the toast takes the PR out of its lane.
    app.effects.clear();
    let frame = draw_at(&mut app, 80, 24);
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), 10, line_of(&frame, "widgets #813")));
    draw_at(&mut app, 80, 24);
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), 10, t.y));
    app.handle_mouse(event(MouseEventKind::Up(MouseButton::Left), 10, t.y));
    let prs = vec![KEY_813.to_string()];
    assert_eq!(organize_ops(&app), [gh_pr_review_dash::organize::Op::LaneUnset { prs }]);
}

/// A click after an edit that the cursor follows (a lane put on hold: its header in ON HOLD once the status comes): the
/// cursor stays on the PR clicked, as after a key's move.
#[test]
fn a_click_ends_the_follow_of_an_edit() {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let dir = Dir::new("lane-click-follow");
    let mut app = app(&dir);
    let mut screen = TestScreen::new();
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    press(&mut app, "vgg]");
    assert_eq!(app.selected_group, Some(GroupId::Lane("Audit log".into())));
    press(&mut app, "Hlater\n");
    run_organize(&mut app);
    let frame = screen.draw(&mut app);
    let y = line_of(&frame, "api     #504");
    app.handle_mouse(MouseEvent {
        kind: MouseEventKind::Down(MouseButton::Left),
        column: 10,
        row: y,
        modifiers: KeyModifiers::NONE,
    });
    app.handle_mouse(MouseEvent {
        kind: MouseEventKind::Up(MouseButton::Left),
        column: 10,
        row: y,
        modifiers: KeyModifiers::NONE,
    });
    assert_eq!(app.selected.as_deref(), Some("github.com/acme/api#504"));
    refresh_from_config(&mut app, &config);
    assert_eq!(app.selected.as_deref(), Some("github.com/acme/api#504"), "not on the held lane's header");
    assert_eq!(app.selected_group, None);
}

/// An older CLI (no `lanes`, no PR's `lane` nor `hold`): every PR is in NO LANE, so a drop there would be its own
/// lane's, and say nothing. The drag is refused as it starts, with the hint to update the CLI.
#[test]
fn a_drag_with_an_older_cli_says_to_update_it() {
    let dir = Dir::new("lane-drag-old-cli");
    let mut app = app(&dir);
    let mut screen = TestScreen::new();
    let mut status = app.status.clone().unwrap();
    status.lanes = None;
    for pr in &mut status.prs {
        pr.lane = None;
        pr.hold = None;
    }
    app.set_status(status);
    press(&mut app, "v");
    let during = drag(&mut app, &mut screen, "widgets #813", "#331");
    assert!(!during.contains("release"), "nothing dragged: {during}");
    assert!(app.mouse.drag.is_none() && app.effects.is_empty());
    let m = message(&app);
    assert_eq!(
        m,
        "This gh pr-review lists no lanes: update it (gh extension upgrade pr-review), then dragging moves PRs"
    );
    assert!(!dir.path("config.json").exists());
}

/// With `--fixtures`, a drop saves nothing, as `L`: no edit, no config written, the message line says so.
#[test]
fn a_drag_with_fixtures_saves_nothing() {
    let dir = Dir::new("lane-drag-fixtures");
    let mut app = app(&dir);
    app.fixtures = true;
    let mut screen = TestScreen::new();
    let config = dir.path("config.json");
    std::fs::write(&config, "{}\n").unwrap();
    press(&mut app, "v");
    drag(&mut app, &mut screen, "widgets #813", "Proxy ");
    assert_eq!(message(&app), "fixtures: holds and lanes aren't saved");
    assert!(!app.effects.iter().any(|e| matches!(e, Effect::Organize(_))));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), "{}\n");
    press(&mut app, "q");
    assert!(app.quitting(), "nothing to wait for");
}

fn key_code(app: &mut App, code: KeyCode, n: usize) {
    for _ in 0..n {
        app.handle_key(KeyEvent::new(code, KeyModifiers::NONE));
    }
}

/// A refresh, as far as the lanes go: the status' lanes are the config file's, in its order.
fn lanes_read(app: &mut App, config: &std::path::Path) {
    let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(config).unwrap()).unwrap();
    let mut status = app.status.clone().unwrap();
    status.lanes = Some(
        v["lanes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|l| Lane { name: l["name"].as_str().unwrap().into(), hold: l.get("hold").map(|_| Hold::default()) })
            .collect(),
    );
    app.set_status(status);
}

/// The refresh after an edit, through the refresh handler: the status as the CLI lists it from the config file, its
/// lanes in order, each PR in the first lane that has it, held through its lane when the lane is held.
fn refresh_from_config(app: &mut App, config: &std::path::Path) {
    let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(config).unwrap()).unwrap();
    let lanes = v["lanes"].as_array().cloned().unwrap_or_default();
    let hold_of = |l: &serde_json::Value| {
        l.get("hold").map(|h| Hold {
            note: h["note"].as_str().map(String::from),
            since: h["since"].as_str().map(String::from),
            lane: None,
        })
    };
    let mut status = app.status.clone().unwrap();
    status.lanes =
        Some(lanes.iter().map(|l| Lane { name: l["name"].as_str().unwrap().into(), hold: hold_of(l) }).collect());
    for pr in &mut status.prs {
        let lane = lanes.iter().find(|l| {
            l["prs"]
                .as_array()
                .is_some_and(|prs| prs.iter().any(|k| k.as_str().is_some_and(|k| k.eq_ignore_ascii_case(&pr.key))))
        });
        pr.lane = lane.map(|l| l["name"].as_str().unwrap().to_string());
        // A hold of its own stands (cli#91's in the fixtures); else its lane's, when held.
        if pr.hold.as_ref().is_none_or(|h| h.lane.is_some()) {
            pr.hold = lane.and_then(|l| hold_of(l).map(|h| Hold { lane: pr.lane.clone(), ..h }));
        }
    }
    app.effects.clear();
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
}

/// The four lanes of the fixtures, as a config file has them: Widget export, Audit log, Docs (held), Proxy (empty).
const FOUR_LANES: &str = r#"{"lanes": [
  {"name": "Widget export", "prs": ["github.com/acme/widgets#813", "github.com/acme/widgets#823"]},
  {"name": "Audit log", "prs": ["github.com/acme/api#512", "github.com/acme/api#486"]},
  {"name": "Docs", "prs": ["github.com/acme/docs#142"], "hold": {"note": "after the Q1 freeze", "since": "2026-11-20"}},
  {"name": "Proxy", "prs": []}
]}
"#;

fn lane_order(config: &std::path::Path) -> Vec<String> {
    let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(config).unwrap()).unwrap();
    v["lanes"].as_array().unwrap().iter().map(|l| l["name"].as_str().unwrap().to_string()).collect()
}

/// The organize edits asked for and not answered yet: the worker's queue.
fn organize_ops(app: &App) -> Vec<gh_pr_review_dash::organize::Op> {
    app.effects
        .iter()
        .filter_map(|e| match e {
            Effect::Organize(req) => Some(req.op.clone()),
            _ => None,
        })
        .collect()
}

/// `:lanes`, opened, and its list read by the worker.
fn open_lanes(app: &mut App) {
    press(app, ":lanes\n");
    assert!(app.lanes_edit.as_ref().is_some_and(|e| e.reading.is_some()), "read by the worker");
    run_organize(app);
}

/// `:lanes`' list: its lanes' names, and the selected one's.
fn lanes_list(app: &App) -> (Vec<String>, Option<String>) {
    let edit = app.lanes_edit.as_ref().unwrap();
    (edit.lanes.iter().map(|l| l.name.clone()).collect(), edit.lanes.get(edit.selected).map(|l| l.name.clone()))
}

/// `:lanes`, one edit at a time: a second `J` before the first's answer asks for nothing (the list says "saving…"; the
/// cursor still moves), nor do `L` and `H`. The answer reads the list from the file, the lane still selected where the
/// file has it, before any status: the next `J` moves the same lane one more.
#[test]
fn lanes_one_edit_at_a_time() {
    use gh_pr_review_dash::organize::Op;
    let dir = Dir::new("lanes-one-at-a-time");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    open_lanes(&mut app);
    press(&mut app, "J");
    let first = Op::LaneMove { lane: "Widget export".into(), position: 2 };
    assert_eq!(organize_ops(&app), std::slice::from_ref(&first));
    // The first write is not made yet: the second key asks for nothing.
    press(&mut app, "J");
    assert_eq!(organize_ops(&app), [first], "no second write queued");
    assert!(TestScreen::new().draw(&mut app).contains("saving…"));
    press(&mut app, "j");
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"), "the cursor moves");
    press(&mut app, "dyrx\n");
    app.handle_key(KeyEvent::new(KeyCode::Up, KeyModifiers::SHIFT));
    assert_eq!(organize_ops(&app).len(), 1, "nor a delete, a rename or shift+up");
    press(&mut app, "\x1b\x1b");
    assert_eq!(app.mode, Mode::Normal);
    press(&mut app, &format!("{ON_813}L"));
    assert!(app.lane_pick.is_none(), "L waits too");
    press(&mut app, "H");
    assert!(app.hold_input.is_none(), "H too");
    assert_eq!(message(&app), "Saving the config…: one edit at a time");
    assert_eq!(organize_ops(&app).len(), 1);
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Audit log", "Widget export", "Docs", "Proxy"]);

    // The answer, no status yet: the list is the file's, the lane selected; J moves it one more.
    open_lanes(&mut app);
    press(&mut app, "J");
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Widget export", "Audit log", "Docs", "Proxy"]);
    let (names, selected) = lanes_list(&app);
    assert_eq!(names, ["Widget export", "Audit log", "Docs", "Proxy"]);
    assert_eq!(selected.as_deref(), Some("Audit log"));
    press(&mut app, "J");
    assert_eq!(organize_ops(&app), [Op::LaneMove { lane: "Audit log".into(), position: 3 }]);
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Widget export", "Docs", "Audit log", "Proxy"]);
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"));
}

/// The list is the file's whatever the status says: a refused rename (the name taken) leaves the list and the cursor
/// on the lane; a failed refresh changes nothing in it; a held lane renamed keeps its PRs and its hold. Each time, the
/// next key acts on the lane the list shows selected.
#[test]
fn lanes_list_is_the_files() {
    use gh_pr_review_dash::organize::{LaneEntry, Op};
    let dir = Dir::new("lanes-the-files");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    open_lanes(&mut app);
    press(&mut app, "j");
    // A refused rename: Audit log to "docs", taken.
    press(&mut app, "r");
    key_code(&mut app, KeyCode::Backspace, 20);
    press(&mut app, "docs\n");
    run_organize(&mut app);
    assert!(message(&app).starts_with("Could not rename the lane Audit log docs: "), "{}", message(&app));
    assert_eq!(std::fs::read_to_string(&config).unwrap(), FOUR_LANES);
    let (names, selected) = lanes_list(&app);
    assert_eq!(names, ["Widget export", "Audit log", "Docs", "Proxy"]);
    assert_eq!(selected.as_deref(), Some("Audit log"));
    press(&mut app, "K");
    assert_eq!(organize_ops(&app), [Op::LaneMove { lane: "Audit log".into(), position: 1 }]);
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Audit log", "Widget export", "Docs", "Proxy"]);

    // A refresh that fails, then one from before the edit: the list stays the file's.
    app.on_worker(WorkerMsg::Status { cached: false, result: Err("gh: offline".into()) });
    assert_eq!(lanes_list(&app), (lane_order(&config), Some("Audit log".into())));
    let before = app.status.clone().unwrap();
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(before) });
    assert_eq!(lanes_list(&app), (lane_order(&config), Some("Audit log".into())));
    press(&mut app, "J");
    assert_eq!(organize_ops(&app), [Op::LaneMove { lane: "Audit log".into(), position: 2 }]);
    run_organize(&mut app);

    // Docs, held, renamed: its PR and its hold kept, selected under its new name.
    press(&mut app, "jr v2\n");
    run_organize(&mut app);
    let edit = app.lanes_edit.clone().unwrap();
    assert_eq!(edit.lanes[edit.selected], LaneEntry { name: "Docs v2".into(), held: true, prs: 1 });
    let screen = TestScreen::new().draw(&mut app);
    let row = screen.lines().find(|l| l.contains("Docs v2")).unwrap();
    assert!(row.contains(" 1 PR on hold"), "{row}");
    press(&mut app, "K");
    assert_eq!(organize_ops(&app), [Op::LaneMove { lane: "Docs v2".into(), position: 2 }]);
}

/// `L`'s lanes are the status', read before a rename: the lane picked, renamed since, is not made again under its old
/// name; the move is refused, the file as it was. "New lane…" makes it.
#[test]
fn l_to_a_lane_renamed_since_is_refused() {
    let dir = Dir::new("lane-renamed-since");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    let renamed = FOUR_LANES.replace("\"Proxy\"", "\"Proxy v2\"");
    std::fs::write(&config, &renamed).unwrap();
    press(&mut app, &format!("{ON_813}Lproxy\n"));
    run_organize(&mut app);
    assert_eq!(message(&app), "Could not move widgets#813 to the lane Proxy: no lane Proxy: it was renamed or deleted");
    assert_eq!(std::fs::read_to_string(&config).unwrap(), renamed);
    // "New lane…" (the query matches Proxy: it is the third choice).
    press(&mut app, "Lproxy");
    key_code(&mut app, KeyCode::Down, 2);
    press(&mut app, "\n\n");
    run_organize(&mut app);
    assert_eq!(message(&app), format!("Lane made: proxy · {KEY_813}: Widget export → proxy"));
}

/// `:lanes` reads the lanes in a worker: until the answer, "reading…" and no key edits; closed meanwhile, the late
/// answer opens nothing; opened again, the first answer is not the new list's. A file it can't read: the list closes
/// and says why.
#[test]
fn lanes_read_by_the_worker() {
    let dir = Dir::new("lanes-read");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    press(&mut app, ":lanes\n");
    assert_eq!(app.mode, Mode::Lanes);
    assert!(TestScreen::new().draw(&mut app).contains("reading…"));
    press(&mut app, "Jnrd");
    app.handle_key(KeyEvent::new(KeyCode::Down, KeyModifiers::SHIFT));
    assert!(organize_ops(&app).is_empty() && app.lanes_edit.as_ref().unwrap().input.is_none(), "nothing to edit yet");
    // Closed before the answer: it opens nothing.
    press(&mut app, "\x1b");
    run_organize(&mut app);
    assert!(app.mode == Mode::Normal && app.lanes_edit.is_none());
    // Closed and opened again: the first answer is not the new list's, the second is.
    press(&mut app, ":lanes\n\x1b:lanes\n");
    let reads = std::mem::take(&mut app.effects);
    assert_eq!(reads.len(), 2);
    let answer = |app: &mut App, effect: &Effect| {
        let Effect::Lanes(req) = effect else { panic!("{effect:?}") };
        let result = gh_pr_review_dash::organize_app::lanes_work(req);
        app.on_worker(WorkerMsg::Lanes { id: req.id, result });
    };
    answer(&mut app, &reads[0]);
    assert!(app.lanes_edit.as_ref().unwrap().reading.is_some(), "the first answer is not this list's");
    answer(&mut app, &reads[1]);
    assert_eq!(lanes_list(&app), (lane_order(&config), Some("Widget export".into())));
    press(&mut app, "J");
    assert_eq!(organize_ops(&app).len(), 1, "read: J edits");
    run_organize(&mut app);
    // A file it can't read.
    press(&mut app, "\x1b");
    std::fs::write(&config, "{ lanes: [] }").unwrap();
    press(&mut app, ":lanes\n");
    run_organize(&mut app);
    assert!(app.mode == Mode::Normal && app.lanes_edit.is_none());
    assert!(message(&app).starts_with("Could not read the lanes: "), "{}", message(&app));
}

/// An edit made whose read back failed: both said; the list stale, no edit from it (the moves still work) until it is
/// read again (esc, `:lanes`).
#[test]
fn lanes_read_back_failed() {
    use gh_pr_review_dash::organize::Op;
    let dir = Dir::new("lanes-read-back");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    open_lanes(&mut app);
    press(&mut app, "J");
    let Some(Effect::Organize(req)) = app.effects.pop() else { panic!("{:?}", app.effects) };
    let (result, _) = gh_pr_review_dash::organize_app::organize_work(&req);
    app.on_worker(WorkerMsg::Organize { id: req.id, op: req.op, result, lanes: Err("config.json: busy".into()) });
    assert_eq!(lane_order(&config), ["Audit log", "Widget export", "Docs", "Proxy"]);
    assert_eq!(
        message(&app),
        "Lane Widget export moved to position 2 · saved, but could not read the lanes back: config.json: busy"
    );
    let screen = TestScreen::new().draw(&mut app);
    assert!(screen.contains("Could not read the lanes back: esc, then :lanes reads them again"), "{screen}");
    assert_eq!(lanes_list(&app).0, ["Widget export", "Audit log", "Docs", "Proxy"], "as it was");
    app.effects.clear();
    press(&mut app, "Jnrdy");
    assert!(organize_ops(&app).is_empty() && app.lanes_edit.as_ref().unwrap().input.is_none());
    press(&mut app, "j");
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"), "the cursor moves");
    // Read again: the file's list, its edits.
    press(&mut app, "\x1b");
    open_lanes(&mut app);
    assert_eq!(lanes_list(&app).0, lane_order(&config));
    press(&mut app, "J");
    assert_eq!(organize_ops(&app), [Op::LaneMove { lane: "Audit log".into(), position: 2 }]);
}

/// `n`: the lane made is selected, unless the cursor moved while it was saved; `ctrl+n` moves (saving or not), it
/// does not make a lane.
#[test]
fn lanes_new_and_the_cursor() {
    let dir = Dir::new("lanes-new-cursor");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    open_lanes(&mut app);
    let ctrl_n = KeyEvent::new(KeyCode::Char('n'), KeyModifiers::CONTROL);
    app.handle_key(ctrl_n);
    assert!(app.lanes_edit.as_ref().unwrap().input.is_none());
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"));
    press(&mut app, "nLater\n");
    run_organize(&mut app);
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Later"), "the cursor stayed: the lane made");
    press(&mut app, "nSoon\n");
    app.handle_key(ctrl_n);
    assert!(app.lanes_edit.as_ref().unwrap().input.is_none(), "ctrl+n while saving: no input");
    press(&mut app, "kk");
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Docs"));
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Widget export", "Audit log", "Docs", "Proxy", "Later", "Soon"]);
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Docs"), "moved while saved: where it was moved");
    // Away and back while saved: moved all the same.
    press(&mut app, "nAgain\njk");
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Docs"));
    run_organize(&mut app);
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Docs"), "moved away and back: where it is");
    // Shift+tab moves while saved; shift+↑ (a reorder) does not.
    press(&mut app, "nOnce more\n");
    app.handle_key(KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT));
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"), "shift+tab moves");
    app.handle_key(KeyEvent::new(KeyCode::Up, KeyModifiers::SHIFT));
    assert_eq!(lanes_list(&app).1.as_deref(), Some("Audit log"), "shift+up does not move");
    assert_eq!(organize_ops(&app).len(), 1);
    run_organize(&mut app);
}

/// `:lanes` opened again while an edit is saved: its read is sent once the edit is answered, not before, so that it
/// sees the file after the edit, and after another writer's change meanwhile; the edit's answer does not end it.
#[test]
fn lanes_opened_while_saving_read_after_the_edit() {
    let dir = Dir::new("lanes-read-deferred");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    open_lanes(&mut app);
    press(&mut app, "J\x1b:lanes\n");
    assert!(!app.effects.iter().any(|e| matches!(e, Effect::Lanes(_))), "no read before the edit's answer");
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Audit log", "Widget export", "Docs", "Proxy"]);
    assert!(app.lanes_edit.as_ref().unwrap().reading.is_some(), "the edit's answer is not the list's read");
    assert!(app.effects.iter().any(|e| matches!(e, Effect::Lanes(_))), "the read, sent now");
    // Another writer, before the read.
    gh_pr_review_dash::organize::apply(
        &config,
        &gh_pr_review_dash::organize::Op::LaneNew { lane: "Infra".into() },
        "x",
    )
    .unwrap();
    run_organize(&mut app);
    assert_eq!(lanes_list(&app), (lane_order(&config), Some("Audit log".into())));
    assert_eq!(lanes_list(&app).0.last().map(String::as_str), Some("Infra"));
}

/// `L`'s choices are the ones it opened with: a refresh meanwhile (the lanes in another order) changes neither what it
/// shows nor what enter picks.
#[test]
fn l_picks_the_choice_it_shows() {
    use gh_pr_review_dash::organize::Op;
    let dir = Dir::new("lane-pick-frozen");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    press(&mut app, &format!("{ON_813}L"));
    key_code(&mut app, KeyCode::Down, 1);
    let before = TestScreen::new().draw(&mut app);
    // Proxy first now, and a new lane: as another dashboard or the CLI left them.
    let reordered = FOUR_LANES.replace(
        "{\"lanes\": [\n",
        "{\"lanes\": [\n  {\"name\": \"Proxy\", \"prs\": []},\n  {\"name\": \"Infra\", \"prs\": []},\n",
    );
    let reordered = reordered.replace(",\n  {\"name\": \"Proxy\", \"prs\": []}\n]", "\n]");
    std::fs::write(&config, &reordered).unwrap();
    refresh_from_config(&mut app, &config);
    assert_eq!(lane_order(&config)[..2], ["Proxy", "Infra"]);
    assert_eq!(app.mode, Mode::LanePick);
    assert_eq!(TestScreen::new().draw(&mut app), before);
    press(&mut app, "\n");
    assert_eq!(
        organize_ops(&app),
        [Op::LaneSet { lane: "Audit log".into(), prs: vec![KEY_813.into()], create: false }]
    );
}

/// A lane held, then renamed, before the status read after the hold: the cursor goes to it in ON HOLD, under its new
/// name.
#[test]
fn a_lane_held_then_renamed_keeps_the_cursor() {
    let dir = Dir::new("lanes-hold-rename");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    press(&mut app, "vgg]");
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::Lane("Audit log".into())));
    press(&mut app, "Hlater\n");
    run_organize(&mut app);
    open_lanes(&mut app);
    press(&mut app, "jr 2\n");
    run_organize(&mut app);
    press(&mut app, "\x1b");
    assert_eq!(app.follow, Some(GroupId::HeldLane("Audit log 2".into())));
    refresh_from_config(&mut app, &config);
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::HeldLane("Audit log 2".into())));
}

/// Two renames of the lane under the list's cursor (the lane view), before the status is read again: the cursor
/// follows the second name too.
#[test]
fn two_renames_before_the_refresh_keep_the_cursor() {
    let dir = Dir::new("lanes-two-renames");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    press(&mut app, "vgg]");
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::Lane("Audit log".into())));
    open_lanes(&mut app);
    press(&mut app, "jr 2\n");
    run_organize(&mut app);
    press(&mut app, "r 3\n");
    run_organize(&mut app);
    assert_eq!(lane_order(&config), ["Widget export", "Audit log 2 3", "Docs", "Proxy"]);
    assert_eq!(app.follow, Some(GroupId::Lane("Audit log 2 3".into())));
    press(&mut app, "\x1b");
    refresh_from_config(&mut app, &config);
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::Lane("Audit log 2 3".into())));
}

/// `H` on a lane's header while ON HOLD is folded, the lane folded too: the status read after the edit has the lane
/// in ON HOLD, which unfolds to show it, folded as it was, the cursor on it; `H` there takes it off hold, and the
/// cursor follows it back. Until the status comes, the cursor stays on its header.
#[test]
fn a_held_lane_keeps_the_cursor_through_the_refresh() {
    let dir = Dir::new("lanes-follow");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, FOUR_LANES).unwrap();
    refresh_from_config(&mut app, &config);
    press(&mut app, "vGz");
    assert_eq!(app.selected_group, Some(GroupId::OnHold));
    press(&mut app, "gg]z");
    let header = |app: &App| app.selected_header().map(|h| (h.id.clone(), h.folded));
    assert_eq!(header(&app), Some((GroupId::Lane("Audit log".into()), true)));
    press(&mut app, "Hlater\n");
    run_organize(&mut app);
    assert!(std::fs::read_to_string(&config).unwrap().contains(r#""name": "Audit log", "prs": ["github.com/acme/api#512", "github.com/acme/api#486"], "hold": {"note": "later""#));
    assert_eq!(header(&app), Some((GroupId::Lane("Audit log".into()), true)), "until the status comes");
    refresh_from_config(&mut app, &config);
    assert_eq!(header(&app), Some((GroupId::HeldLane("Audit log".into()), true)));
    assert!(!app.folded.contains(&GroupId::OnHold), "ON HOLD unfolded to show it");
    press(&mut app, "H");
    run_organize(&mut app);
    assert!(!std::fs::read_to_string(&config).unwrap().contains("later"));
    refresh_from_config(&mut app, &config);
    assert_eq!(header(&app), Some((GroupId::Lane("Audit log".into()), true)));
    // A cursor moved meanwhile goes where it was moved.
    press(&mut app, "Hlater\n");
    run_organize(&mut app);
    press(&mut app, "gg");
    refresh_from_config(&mut app, &config);
    assert_eq!(header(&app), Some((GroupId::Lane("Widget export".into()), false)));
}

/// `L`, `H` on a lane's header, and `:lanes`: each edit through the worker (`organize::apply`), the config's lanes
/// rewritten, the rest of the file byte for byte, then a refresh. `L`: a lane matched by its name, "No lane", "New
/// lane…" (its name, then the move). `H` on a lane's header (the lane view): a note, then the lane on hold; on a held
/// lane's, off hold. `:lanes`: move up, rename, delete (after a confirm), new.
#[test]
fn lanes_through_the_worker() {
    let dir = Dir::new("lanes");
    let mut app = app(&dir);
    let config = dir.path("config.json");
    let head = "{\n  \"roots\": [\"~/repos\"],\n  \"lanes\": [\n";
    let tail = "\n  ],\n  \"dash\": {\"refresh_minutes\": 5}\n}\n";
    let we = |prs: &str| format!(r#"    {{"name": "Widget export", "prs": [{prs}]}}"#);
    let audit = r#"    {"name": "Audit log", "prs": ["github.com/acme/api#512", "github.com/acme/api#486"]}"#;
    let docs_prs = r#"    {"name": "Docs", "prs": ["github.com/acme/docs#142"]"#;
    let docs_hold = r#", "hold": {"note": "after the Q1 freeze", "since": "2026-11-20"}}"#;
    let docs = format!("{docs_prs}{docs_hold}");
    let proxy = |prs: &str| format!(r#"    {{"name": "Proxy", "prs": [{prs}]}}"#);
    let file = |lanes: &[&str]| format!("{head}{}{tail}", lanes.join(",\n"));
    let both = r#""github.com/acme/widgets#813", "github.com/acme/widgets#823""#;
    std::fs::write(&config, file(&[&we(both), audit, &docs, &proxy("")])).unwrap();
    let k813 = r#""github.com/acme/widgets#813""#;
    let k823 = r#""github.com/acme/widgets#823""#;

    // L: "prox" matches Proxy; the PR leaves Widget export in the same edit.
    press(&mut app, &format!("{ON_813}L"));
    assert_eq!(app.mode, Mode::LanePick);
    press(&mut app, "prox\n");
    assert_eq!(app.mode, Mode::Normal);
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, &docs, &proxy(k813)]));
    assert_eq!(message(&app), format!("{KEY_813}: Widget export → Proxy"));
    assert_eq!(app.effects.last(), Some(&Effect::Refresh));

    // L, then "No lane": after the four lanes.
    app.effects.clear();
    press(&mut app, "L");
    key_code(&mut app, KeyCode::Down, 4);
    press(&mut app, "\n");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), file(&[&we(k823), audit, &docs, &proxy("")]));
    assert_eq!(message(&app), format!("{KEY_813}: out of Proxy"));

    // L, "New lane…" (no lane matches the query: it is the second choice), its name the query, then made and moved to.
    press(&mut app, "LStorage v2");
    key_code(&mut app, KeyCode::Down, 1);
    press(&mut app, "\n");
    assert_eq!(app.lane_pick.as_ref().and_then(|p| p.naming.as_deref()), Some("Storage v2"));
    press(&mut app, "\n");
    run_organize(&mut app);
    let storage = |name: &str| format!(r#"    {{"name": "{name}", "prs": [{k813}]}}"#);
    assert_eq!(
        std::fs::read_to_string(&config).unwrap(),
        file(&[&we(k823), audit, &docs, &proxy(""), &storage("Storage v2")])
    );
    assert_eq!(message(&app), format!("Lane made: Storage v2 · {KEY_813} → Storage v2"));
    lanes_read(&mut app, &config);

    // H on a lane's header, in the lane view: its note, then the lane on hold.
    app.effects.clear();
    press(&mut app, "vgg]");
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::Lane("Audit log".into())));
    press(&mut app, "Hafter the audit\n");
    run_organize(&mut app);
    let today = gh_pr_review_dash::organize::today();
    let audit_held =
        format!(r#"{}, "hold": {{"note": "after the audit", "since": "{today}"}}}}"#, audit.strip_suffix('}').unwrap());
    let lanes_now = |audit: &str, docs: &str| file(&[&we(k823), audit, docs, &proxy(""), &storage("Storage v2")]);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), lanes_now(&audit_held, &docs));
    assert_eq!(message(&app), "Lane Audit log on hold (H takes it off hold)");
    assert_eq!(app.follow, Some(GroupId::HeldLane("Audit log".into())), "the cursor follows it to ON HOLD");
    refresh_from_config(&mut app, &config);
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::HeldLane("Audit log".into())));

    // H on a held lane's header in ON HOLD: off hold, without a question.
    press(&mut app, "G[");
    assert_eq!(app.selected_header().map(|h| h.id.clone()), Some(GroupId::HeldLane("Docs".into())));
    press(&mut app, "H");
    assert!(app.dialog.is_none() && app.mode == Mode::Normal);
    run_organize(&mut app);
    let docs_free = format!("{docs_prs}}}");
    assert_eq!(std::fs::read_to_string(&config).unwrap(), lanes_now(&audit_held, &docs_free));
    assert_eq!(message(&app), "Lane Docs off hold");
    lanes_read(&mut app, &config);

    // :lanes: Storage v2 (the fifth) up one, renamed; Proxy deleted after a confirm (n keeps it); a new lane.
    open_lanes(&mut app);
    assert_eq!(app.mode, Mode::Lanes);
    press(&mut app, "jjjjK");
    run_organize(&mut app);
    let moved = file(&[&we(k823), &audit_held, &docs_free, &storage("Storage v2"), &proxy("")]);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), moved);
    assert_eq!(message(&app), "Lane Storage v2 moved to position 4");
    lanes_read(&mut app, &config);
    press(&mut app, "r (API)\n");
    run_organize(&mut app);
    let renamed = file(&[&we(k823), &audit_held, &docs_free, &storage("Storage v2 (API)"), &proxy("")]);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), renamed);
    assert_eq!(message(&app), "Lane Storage v2 renamed Storage v2 (API)");
    lanes_read(&mut app, &config);
    app.effects.clear();
    press(&mut app, "jdn");
    assert!(app.effects.is_empty(), "n keeps it");
    press(&mut app, "dy");
    run_organize(&mut app);
    let deleted = file(&[&we(k823), &audit_held, &docs_free, &storage("Storage v2 (API)")]);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), deleted);
    assert_eq!(message(&app), "Lane Proxy deleted (0 PRs in no lane now)");
    lanes_read(&mut app, &config);
    press(&mut app, "nLater\n");
    run_organize(&mut app);
    let later = r#"    {"name": "Later", "prs": []}"#;
    let made = file(&[&we(k823), &audit_held, &docs_free, &storage("Storage v2 (API)"), later]);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), made);
    assert_eq!(message(&app), "Lane made: Later");
    assert_eq!(app.mode, Mode::Lanes, "the list stays open");
    press(&mut app, "\x1b");
    assert_eq!(app.mode, Mode::Normal);

    // A lane named twice: refused, the file as it was, no refresh.
    lanes_read(&mut app, &config);
    app.effects.clear();
    open_lanes(&mut app);
    press(&mut app, "rx");
    key_code(&mut app, KeyCode::Backspace, 30);
    press(&mut app, "later\n");
    run_organize(&mut app);
    assert_eq!(std::fs::read_to_string(&config).unwrap(), made);
    assert!(message(&app).starts_with("Could not rename the lane Widget export later: "), "{}", message(&app));
    assert!(app.effects.is_empty(), "a refresh after a failed edit: {:?}", app.effects);
}

/// `L` into a held lane and back out, each followed by the refresh that lists the PRs so: a move reads and lights
/// nothing. A read PR stays read and an unread one (its NOW stage never opened) stays unread, held and off hold; the
/// moves write no acknowledgment.
#[test]
fn a_lane_move_through_a_held_lane_reads_nothing() {
    const API_486: &str = "github.com/acme/api#486";
    let dir = Dir::new("lane-move-reads");
    std::fs::write(
        dir.path("config.json"),
        "{\"lanes\": [{\"name\": \"Docs\", \"prs\": [], \"hold\": {\"note\": \"Q1\", \"since\": \"2026-11-20\"}}]}\n",
    )
    .unwrap();
    let mut app = app(&dir);
    app.turn_reads = saved_reads(&app, &[API_504]);
    refresh_with(&mut app, |_| {});
    app.turn_reads.take_changes();
    assert!(!unread(&app, API_504) && unread(&app, API_486));
    // As the refresh lists them: in Docs and held through it, or in no lane.
    let in_docs = |s: &mut gh_pr_review_dash::model::Status, docs: bool| {
        for key in [API_504, API_486] {
            let hold = Hold { note: Some("Q1".into()), since: Some("2026-11-20".into()), lane: Some("Docs".into()) };
            set_hold(s, key, docs.then_some(hold));
            s.prs.iter_mut().find(|p| p.key == key).unwrap().lane = docs.then(|| "Docs".to_string());
        }
    };
    let move_both = |app: &mut App, keys: &str| {
        for key in [API_504, API_486] {
            app.selected = Some(key.into());
            press(app, keys);
            if keys == "L" {
                // "No lane": after the four lanes.
                key_code(app, KeyCode::Down, 4);
                press(app, "\n");
            }
            run_organize(app);
        }
    };

    move_both(&mut app, "Ldocs\n");
    assert_eq!(message(&app), format!("{API_486} → Docs"));
    assert!(app.turn_reads.take_changes().is_none_or(|c| c.is_empty()), "L writes no acknowledgment");
    refresh_with(&mut app, |s| in_docs(s, true));
    assert!(app.status.as_ref().unwrap().find(API_504).unwrap().is_held());
    assert!(!unread(&app, API_504), "read, held");
    assert!(unread(&app, API_486), "unread, held");

    move_both(&mut app, "L");
    assert_eq!(message(&app), format!("{API_486}: out of Docs"));
    assert!(app.turn_reads.take_changes().is_none_or(|c| c.is_empty()), "L writes no acknowledgment");
    refresh_with(&mut app, |s| in_docs(s, false));
    assert!(!unread(&app, API_504), "read, off hold");
    assert!(unread(&app, API_486), "unread, off hold");
}

/// `:unmute` closed (esc) before the worker answers: the late answer opens nothing.
#[test]
fn a_dismissed_unmute_does_not_reopen() {
    let dir = Dir::new("unmute-late");
    let mut app = app(&dir);
    std::fs::write(dir.path("config.json"), r#"{"ignore": ["acme/legacy"]}"#).unwrap();
    press(&mut app, ":unmute\n");
    assert!(matches!(app.dialog, Some(Dialog::Working { .. })));
    press(&mut app, "\x1b");
    assert!(app.dialog.is_none());
    run_ignore(&mut app);
    assert_eq!(app.mode, Mode::Normal);
    assert!(app.dialog.is_none() && app.unmute_entries.is_empty());
    // Asked again: it opens.
    press(&mut app, ":unmute\n");
    run_ignore(&mut app);
    assert_eq!(app.mode, Mode::Unmute);
}

/// A fake `gh` in `dir` (`tests/fake-gh-pr-review.sh`) whose `status` prints the stale PRs' fixture; it logs each call.
fn stale_cli(dir: &Dir) -> Source {
    let gh = dir.path("gh");
    std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake-gh-pr-review.sh"), &gh).unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/stale/status.json"), dir.path("status.json"))
        .unwrap();
    Source::Cli(vec![gh.display().to_string(), "pr-review".into()])
}

/// `:mute-stale`: the stale PRs read from the status cache (`status --json --cached --all`), yours checked, the review
/// requests not; one more checked, a confirm (esc goes back to the list), then the checked keys in the ignore list in
/// one edit (the rest of the file as it was), the message and a refresh. The CLI ran `status` only: nothing posted.
#[test]
fn mute_stale_prs() {
    let dir = Dir::new("mute-stale");
    let src = stale_cli(&dir);
    let mut app = app(&dir);
    app.now = gh_pr_review_dash::model::parse_time("2026-11-26T09:12:00Z").unwrap();
    let config = dir.path("config.json");
    std::fs::write(&config, "{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\"]\n}\n").unwrap();
    press(&mut app, ":mute-stale\n");
    assert!(matches!(&app.dialog, Some(Dialog::Working { title, .. }) if title.contains("Mute stale PRs")));
    pump(&mut app, &src, |a| a.mode == Mode::MuteStale);
    let list = app.mute_stale.as_ref().unwrap();
    assert_eq!(list.rows.len(), 17);
    assert_eq!(list.checked_keys().len(), 14);
    assert!(list.source.starts_with("From the status cache"), "{}", list.source);
    // The last review request checked too: 15.
    press(&mut app, "G \n");
    let Some(Dialog::MuteStale { keys, .. }) = &app.dialog else { panic!("{:?}", app.dialog) };
    assert_eq!(keys.len(), 15);
    assert_eq!(keys.last().unwrap(), "git.example.com/platform/infra#61");
    // Cancel: back to the list, as it was.
    press(&mut app, "\x1b");
    assert!(app.dialog.is_none());
    assert_eq!(app.mode, Mode::MuteStale);
    assert_eq!(app.mute_stale.as_ref().unwrap().checked_keys().len(), 15);
    press(&mut app, "\n");
    // The key handler only asks the worker.
    press(&mut app, "\n");
    assert_eq!(app.mode, Mode::Normal);
    assert!(app.mute_stale.is_none());
    assert!(matches!(app.effects.last(), Some(Effect::Ignore(_))));
    assert!(std::fs::read_to_string(&config).unwrap().contains("[\"acme/legacy\"]"));
    pump(&mut app, &src, |a| message(a).starts_with("Muted"));
    assert_eq!(message(&app), "Muted 15 PRs (:unmute lists them)");
    let keys = [
        "github.com/mira-dev/demo-carousel#3",
        "github.com/mira-dev/scratch#41",
        "github.com/mira-dev/scratch#42",
        "github.com/acme/widgets#512",
        "github.com/mira-dev/dotfiles#7",
        "git.example.com/platform/infra#88",
        "github.com/mira-dev/demo-forms#2",
        "github.com/acme/api#300",
        "github.com/mira-dev/scratch#43",
        "github.com/mira-dev/scratch#44",
        "github.com/mira-dev/demo-tabs#1",
        "github.com/mira-dev/demo-tabs#2",
        "github.com/acme/widgets#540",
        "github.com/mira-dev/sandbox#9",
        "git.example.com/platform/infra#61",
    ];
    let list = keys.iter().map(|k| format!("\"{k}\"")).collect::<Vec<_>>().join(", ");
    assert_eq!(
        std::fs::read_to_string(&config).unwrap(),
        format!("{{\n  \"roots\": [\"~/repos\"],\n  \"ignore\": [\"acme/legacy\", {list}]\n}}\n")
    );
    // The refresh, then. The CLI's calls are reads: the stale PRs', then the refresh's (status and the inbox, as every
    // refresh reads them, in two workers); none posts. Both workers answered: the status (`refreshing` ends) and the
    // inbox (unread until then), so both calls are logged.
    assert!(app.refreshing && app.inbox.data.is_none());
    pump(&mut app, &src, |a| !a.refreshing && a.inbox.data.is_some());
    let calls = dir.read("calls");
    let mut calls: Vec<&str> = calls.lines().collect();
    assert_eq!(calls[0], "status --json --cached --all");
    calls.sort_unstable();
    assert_eq!(calls, ["shepherd inbox --json", "status --json", "status --json --cached --all"]);

    // Again, with them all muted already (the cache does not know yet): nothing written, no refresh.
    let before = std::fs::read_to_string(&config).unwrap();
    press(&mut app, ":mute-stale\n");
    pump(&mut app, &src, |a| a.mode == Mode::MuteStale);
    press(&mut app, "G \n\n");
    pump(&mut app, &src, |a| a.message.as_ref().is_some_and(|m| m.text.contains("already")));
    assert_eq!(message(&app), "The 15 PRs were in the ignore list already");
    assert_eq!(std::fs::read_to_string(&config).unwrap(), before);
    assert!(!app.refreshing && app.effects.is_empty(), "{:?}", app.effects);
}

/// Mute, then `q` before the worker answers (one batch of events, as a quick "enter, q" is): the dashboard does not
/// quit until the checked keys are in the ignore list, then quits.
#[test]
fn q_right_after_mute_stale_waits_for_the_edit() {
    let dir = Dir::new("mute-stale-quit");
    let src = stale_cli(&dir);
    let mut app = app(&dir);
    let config = dir.path("config.json");
    std::fs::write(&config, "{}\n").unwrap();
    press(&mut app, ":mute-stale\n");
    pump(&mut app, &src, |a| a.mode == Mode::MuteStale);
    press(&mut app, "\n\nq");
    assert!(app.should_quit && !app.quitting(), "not while the mute is being saved");
    assert_eq!(message(&app), "Muting 14 PRs…: quits once they are in the ignore list");
    pump(&mut app, &src, |a| a.quitting());
    assert_eq!(message(&app), "Muted 14 PRs (:unmute lists them)");
    assert_eq!(std::fs::read_to_string(&config).unwrap().matches("github.com/").count(), 13);
}

/// The same, with a write that fails (a malformed config): no quit, the error stays on the message line; `q` then
/// quits.
#[test]
fn q_right_after_a_failed_mute_stale_does_not_quit() {
    let dir = Dir::new("mute-stale-quit-fail");
    let src = stale_cli(&dir);
    let mut app = app(&dir);
    std::fs::write(dir.path("config.json"), "{ roots: [] }").unwrap();
    press(&mut app, ":mute-stale\n");
    pump(&mut app, &src, |a| a.mode == Mode::MuteStale);
    press(&mut app, "\n\nq");
    assert!(!app.quitting());
    pump(&mut app, &src, |a| a.message.as_ref().is_some_and(|m| m.error));
    assert!(!app.quitting() && !app.should_quit, "the error is to be seen");
    assert!(message(&app).starts_with("Could not mute the 14 PRs: "), "{}", message(&app));
    assert_eq!(std::fs::read_to_string(dir.path("config.json")).unwrap(), "{ roots: [] }");
    // Control: q now quits at once.
    press(&mut app, "q");
    assert!(app.quitting());
}

/// Without a status cache, `:mute-stale` reads GitHub (`status --json --all`) and says so; with nothing checked,
/// enter mutes nothing; a malformed config is refused and left as it is; esc closes.
#[test]
fn mute_stale_without_a_cache() {
    let dir = Dir::new("mute-stale-no-cache");
    let src = stale_cli(&dir);
    std::fs::write(dir.path("no-cache"), "").unwrap();
    let mut app = app(&dir);
    std::fs::write(dir.path("config.json"), "{ roots: [] }").unwrap();
    press(&mut app, ":mute-stale\n");
    pump(&mut app, &src, |a| a.mode == Mode::MuteStale);
    assert_eq!(app.mute_stale.as_ref().unwrap().source, "There was no status cache: read from GitHub now.");
    assert_eq!(dir.read("calls"), "status --json --cached --all\nstatus --json --all\n");
    // Nothing checked: a message, no dialog.
    press(&mut app, "a\n");
    assert!(app.dialog.is_none() && message(&app).starts_with("Nothing checked"), "{}", message(&app));
    press(&mut app, "a\ny");
    pump(&mut app, &src, |a| a.message.as_ref().is_some_and(|m| m.error));
    assert!(message(&app).starts_with("Could not mute the 14 PRs: ") && message(&app).contains("is not valid JSON"));
    assert_eq!(std::fs::read_to_string(dir.path("config.json")).unwrap(), "{ roots: [] }");
    assert!(app.effects.is_empty(), "a refresh after a failed edit: {:?}", app.effects);
    // esc closes the list; a late answer to a dismissed read opens nothing.
    press(&mut app, ":mute-stale\n\x1b");
    assert!(app.dialog.is_none());
    let (tx, rx) = mpsc::channel();
    for effect in app.effects.drain(..) {
        cli::spawn(&src, effect, tx.clone());
    }
    drop(tx);
    while let Ok(Event::Worker(msg)) = rx.recv_timeout(Duration::from_secs(10)) {
        app.on_worker(msg);
    }
    assert_eq!(app.mode, Mode::Normal);
    assert!(app.dialog.is_none() && app.mute_stale.is_none());
    assert!(dir.read("calls").lines().all(|l| l.starts_with("status ")), "{}", dir.read("calls"));
}

/// The loop check's stop offers "ask an agent": `a` there runs it (here: no worktree, so it says so).
#[test]
fn the_loop_checks_stop_asks_an_agent() {
    let dir = Dir::new("stop");
    let mut app = app(&dir);
    let (tx, _) = mpsc::channel();
    app.enable_jobs(PathBuf::from("/dev/null/jobs"), vec!["gh".into(), "pr-review".into()], tx);
    press(&mut app, &format!("{ON_813}r"));
    let Some(Effect::Check(req)) = app.effects.pop() else { panic!() };
    let decision: LoopDecision = serde_json::from_str(r#"{"next_round":15,"decision":"stop"}"#).unwrap();
    let answer = CheckAnswer { code: 3, decision, login: "ana".into(), host: "github.com".into() };
    app.on_worker(gh_pr_review_dash::app::WorkerMsg::Check { id: req.id, result: Box::new(Ok(answer)) });
    let Some(dialog) = &app.dialog else { panic!() };
    assert_eq!(dialog.buttons().iter().map(|b| b.0).collect::<Vec<_>>(), ["Run anyway", "Ask an agent", "Cancel"]);
    assert_eq!(dialog.selected(), 2, "Cancel is the default");
    press(&mut app, "a");
    assert!(matches!(&app.dialog, Some(Dialog::Session { need: NeedsWorktree::Agent, .. })));
    press(&mut app, "y");
    assert!(matches!(app.dialog, Some(Dialog::Working { .. })));
    assert!(matches!(app.effects.last(), Some(Effect::Brief(_))));
    // Without the worktree: the dialog that says so.
    std::fs::remove_dir_all(dir.path("worktree")).unwrap();
    press(&mut app, "\x1b");
    press(&mut app, "a");
    assert!(matches!(&app.dialog, Some(Dialog::NoWorktree { path: Some(_), .. })));
}

/// A fake CLI for `session`: logs its arguments; with `<dir>/refuse`, writes the reason to the error file and exits
/// 125 without running the program, as `gh pr-review session` does when a run holds the PR's lock; else runs the program
/// after `--` (in the worktree it is given, `<dir>/worktree`).
fn session_cli(dir: &Dir) -> Vec<String> {
    let script = dir.path("cli-session");
    let d = dir.0.display().to_string().replace('\'', r"'\''");
    let body = format!(
        r#"d='{d}'
printf '%s\n' "$@" >"$d/session.args"
printf '%s\n' "${{GH_PR_REVIEW_STATE-unset}}" >"$d/session.state"
printf '%s\n' "${{PATH-unset}}" >"$d/session.path"
pwd -P >"$d/session.cwd"
[ "$1" = session ] || exit 9
err=; [ "$3" = --error-file ] && err=$4
if [ -e "$d/refuse" ]; then
    echo "Error: another review of this PR is running (pid 4242). Lock: /state/lock" >"$err"
    exit 125
fi
while [ "$1" != -- ]; do shift; done; shift
cd "$d/worktree" && exec "$@""#
    );
    std::fs::write(&script, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    vec![script.display().to_string()]
}

/// With the CLI, `a`, `w` and `e` run through `gh pr-review session <url> --error-file <file> -- <program>`: under the
/// PR's locks. A session that can't start says why (from its error file), and the file is removed.
#[test]
fn a_w_and_e_run_through_the_session() {
    let dir = Dir::new("session");
    let mut app = app(&dir);
    app.cli = Some(session_cli(&dir));
    let shell = dir.fake("shell", 0, false);
    app.tools.shell = Some(shell.display().to_string());
    press(&mut app, &format!("{ON_813}w\n"));
    let h = app.handover.clone().unwrap();
    let file = h.error_file.clone().expect("an error file");
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    let f = file.display().to_string();
    let cli = &session_cli(&dir)[0];
    let s = shell.display().to_string();
    assert_eq!(h.program.argv, [cli.as_str(), "session", URL_813, "--error-file", f.as_str(), "--", s.as_str()]);
    assert_eq!(h.program.cwd, None, "the session goes to the worktree, under the locks");
    let mut screen = TestScreen::new();
    let (outcome, _) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(0));
    assert_eq!(dir.read("shell.out.cwd").trim(), dir.path("worktree").display().to_string());
    assert_eq!(message(&app), "Back from the shell");
    assert!(!file.exists(), "the error file is removed");

    // A run holds the PR's lock: the session refuses, and says why.
    std::fs::write(dir.path("refuse"), "").unwrap();
    std::fs::remove_file(dir.path("shell.out.cwd")).unwrap();
    press(&mut app, "w\n");
    let file = app.handover.as_ref().unwrap().error_file.clone().unwrap();
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(125));
    assert!(dir.read("shell.out.cwd").is_empty(), "the shell ran");
    let want = "Could not run the shell: another review of this PR is running (pid 4242). Lock: /state/lock";
    assert_eq!(message(&app), want);
    assert!(frame.contains("another review of this PR is running"), "{frame}");
    assert!(!file.exists());

    // e: the editor through the session too.
    std::fs::remove_file(dir.path("refuse")).unwrap();
    std::fs::create_dir_all(dir.path("worktree/docs")).unwrap();
    std::fs::write(dir.path("worktree/docs/export.md"), "the PR's").unwrap();
    let editor = dir.fake("editor", 0, false);
    app.tools.editor = Some(actions::shell_quote(&editor.display().to_string()));
    press(&mut app, "3\tje");
    let h = app.handover.clone().unwrap();
    assert_eq!(h.program.argv[1..3], ["session", URL_813]);
    assert_eq!(h.program.argv[5..8], ["--", "sh", "-c"]);
    hand_over(&mut app, &mut screen);
    assert_eq!(dir.read("editor.out.cwd").trim(), dir.path("worktree").display().to_string());
    assert_eq!(message(&app), format!("Back from the editor · {}", actions_app::EDITOR_NOTE));
}

/// A new detail with fewer findings than the cursor's row (a later round fixed most): the cursor is on the last one,
/// the one drawn as selected, and `e` opens that one, not "No finding selected".
#[test]
fn the_finding_cursor_after_a_shorter_detail() {
    let dir = Dir::new("cursor");
    let mut app = app(&dir);
    let editor = dir.fake("editor", 0, false);
    app.tools.editor = Some(actions::shell_quote(&editor.display().to_string()));
    press(&mut app, &format!("{ON_813}3\t"));
    press(&mut app, &"j".repeat(30));
    let before = app.detail.cursor;
    assert!(before > 1, "{before}");
    // The same PR's detail again, its last code review down to one finding: F127, docs/export.md:282.
    let mut show = fixtures().show(KEY_813, URL_813, None).unwrap();
    let latest = show.rounds.iter_mut().rev().find(|r| r.is_code_review()).unwrap();
    latest.findings = Some(latest.findings().iter().filter(|f| f.id.as_deref() == Some("F127")).cloned().collect());
    latest.later.clear();
    app.set_show(KEY_813, Ok(show));
    assert_eq!(app.detail.cursor, 0, "the cursor is clamped to the list");
    assert_eq!(app.selected_finding().unwrap().id.as_deref(), Some("F127"));
    let mut screen = TestScreen::new();
    let frame = screen.draw(&mut app);
    let row = frame.lines().find(|l| l.contains("F127")).expect("F127 drawn");
    assert!(row.contains(app.theme.bar()), "the drawn cursor is on F127: {row}");
    std::fs::create_dir_all(dir.path("worktree/docs")).unwrap();
    std::fs::write(dir.path("worktree/docs/export.md"), "x").unwrap();
    press(&mut app, "e");
    assert!(app.handover.is_some(), "{}", message(&app));
}

/// `E` (inbox, Shepherd tab): `gh pr-review shepherd edit <id>` takes the terminal (it opens `$EDITOR` on the draft's
/// text); then the inbox is read again, for the text. A draft of `none` has no text; with `--fixtures`, no CLI.
#[test]
fn edit_a_draft_hands_the_terminal_to_shepherd_edit() {
    let dir = Dir::new("edit-draft");
    let mut app = app(&dir);
    app.set_inbox(fixtures().inbox());
    let cli = dir.fake("gh-pr-review", 0, false);
    // The fixtures have no CLI: said, nothing runs.
    press(&mut app, "IE");
    assert!(app.handover.is_none() && message(&app).contains("--fixtures"), "{}", message(&app));
    app.cli = Some(vec![cli.display().to_string()]);
    app.effects.clear();
    press(&mut app, "E");
    let mut screen = TestScreen::new();
    let (outcome, frame) = hand_over(&mut app, &mut screen);
    assert_eq!(outcome, Outcome::Exited(0));
    assert_eq!(dir.read("gh-pr-review.out.args"), "shepherd\nedit\nwidgets-813-261126T084000\n");
    assert_eq!(
        message(&app),
        "Back from the editor (shepherd edit widgets-813-261126T084000) · the draft's text is read again"
    );
    assert!(frame.contains("SHEPHERD DRAFTS"), "the inbox drawn again");
    assert!(app.effects.iter().any(|e| matches!(e, Effect::Inbox(_))), "{:?}", app.effects);
    // From the Shepherd tab: the PR's draft.
    press(&mut app, "\x1b");
    press(&mut app, &format!("{ON_813}5E"));
    hand_over(&mut app, &mut screen);
    assert_eq!(dir.read("gh-pr-review.out.args"), "shepherd\nedit\nwidgets-813-261126T084000\n");
}

/// A fake `herdr`: logs each call's arguments to `<dir>/herdr.<n>`; `tab create` answers its new pane, as herdr does
/// (unless `<dir>/herdr-fail` is there: an error, JSON on stderr); `pane run` runs the command it would type into the
/// new tab's shell: in the folder `tab create` was given (`--cwd`, the worktree), with none of the dashboard's
/// environment (as a multiplexer's server may start it). If the shell survives the command, it records that it
/// would show a prompt again. In `<dir>/bin`, for the app's `PATH`.
fn fake_herdr(dir: &Dir) -> PathBuf {
    let bin = dir.path("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let d = dir.0.display().to_string().replace('\'', r"'\''");
    let body = format!(
        r#"d='{d}'
n=$(ls "$d" | grep -c '^herdr\.')
printf '%s\n' "$@" >"$d/herdr.$n"
case "$1 $2" in
"tab create")
    if [ -e "$d/herdr-fail" ]; then
        echo '{{"error":{{"code":"not_found","message":"workspace w7 not found"}}}}' >&2
        exit 1
    fi
    while [ $# -gt 0 ] && [ "$1" != --cwd ]; do shift; done
    [ $# -ge 2 ] || {{ echo 'tab create: no --cwd' >&2; exit 2; }}
    printf '%s' "$2" >"$d/tab.cwd"
    echo '{{"id":"1","result":{{"tab":{{"tab_id":"w7:t3"}},"root_pane":{{"pane_id":"w7:p12"}}}}}}' ;;
"pane run")
    [ "$3" = w7:p12 ] && cd "$(cat "$d/tab.cwd")" || exit 2
    env -i /bin/sh -c "$4"'; : >"$1"' sh "$d/tab.prompt" </dev/null ;;
*) exit 2 ;;
esac"#
    );
    let path = bin.join("herdr");
    std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    bin
}

/// Held by the tests that make tab scripts: `tab_scripts` sees every one this process made, another test's too.
static TAB_SCRIPTS: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// The tab scripts this process left in the temporary folder.
fn tab_scripts() -> Vec<PathBuf> {
    let prefix = format!("gh-pr-review-dash-tab-{}-", std::process::id());
    std::fs::read_dir(std::env::temp_dir())
        .unwrap()
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(&prefix)))
        .collect()
}

/// `a` in a herdr pane: the dialog says where it opens; the brief, then a new herdr tab in the dashboard's workspace,
/// in the worktree, named for the PR, focused. The shell is replaced by the script (the pane ends when it does):
/// the session (without an error file: the tab shows why it did not start) and the agent, its placeholders set.
/// The dashboard keeps its terminal. herdr failing: said, and the script removed.
#[test]
fn ask_an_agent_in_a_new_herdr_tab() {
    let _scripts = TAB_SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = Dir::new("herdr");
    let mut app = app(&dir);
    app.cli = Some(session_cli(&dir));
    let bin = fake_herdr(&dir);
    app.tools.path = Some(format!("{}:/usr/bin:/bin", bin.display()).into());
    app.tools.term =
        gh_pr_review_dash::tab::TermContext { herdr: true, herdr_workspace: Some("w7".into()), ..Default::default() };
    let agent = dir.fake("agent", 0, false);
    app.config.agent.command = format!(
        "{} \"Read {{brief}}\" {{pr}} N={{number}} {{url}} \"{{worktree}}\"",
        actions::shell_quote(&agent.display().to_string())
    );
    press(&mut app, ON_813);
    press(&mut app, "a");
    let mut screen = TestScreen::new();
    let frame = screen.draw(&mut app);
    assert!(frame.contains("It opens in a new herdr tab: the dashboard stays here."), "{frame}");
    press(&mut app, "\n");
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert!(app.handover.is_none(), "the dashboard keeps its terminal");
    assert_eq!(
        message(&app),
        "The agent is open in a new herdr tab: a round or preview of widgets#813 is refused until it ends"
    );
    assert!(!dir.path("tab.prompt").exists(), "the agent's shell must not return to a prompt");

    let worktree = dir.path("worktree");
    let wt = worktree.display().to_string();
    assert_eq!(
        dir.read("herdr.0"),
        format!("tab\ncreate\n--workspace\nw7\n--cwd\n{wt}\n--label\nagent widgets#813\n--focus\n")
    );
    let run = dir.read("herdr.1");
    let typed = run.strip_prefix("pane\nrun\nw7:p12\n").expect(&run).trim_end();
    let script = typed.strip_prefix("exec sh '").and_then(|s| s.strip_suffix('\'')).expect(typed);
    assert!(!PathBuf::from(script).exists(), "the script removes itself");
    let session = dir.read("session.args");
    assert!(session.starts_with(&format!("session\n{URL_813}\n--\nsh\n-c\n")), "no error file: {session}");
    // The tab's environment is not the dashboard's: the session gets its state folder, and starts in its folder
    // (where a relative CLI path is the dashboard's), not in the worktree the tab starts in.
    assert_eq!(dir.read("session.state").trim(), dir.path("state").display().to_string());
    assert_eq!(dir.read("tab.cwd"), wt, "the tab starts in the worktree");
    let cwd = std::env::current_dir().unwrap().canonicalize().unwrap();
    assert_ne!(cwd.display().to_string(), wt);
    assert_eq!(dir.read("session.cwd").trim(), cwd.display().to_string());
    assert_eq!(dir.read("session.path").trim(), format!("{}:/usr/bin:/bin", bin.display()), "the dashboard's PATH");
    let brief =
        std::fs::read_dir(dir.path("state/github.com/acme/widgets/813")).unwrap().next().unwrap().unwrap().path();
    assert_eq!(dir.read("agent.out.args"), format!("Read {}\n{KEY_813}\nN=813\n{URL_813}\n{wt}\n", brief.display()));
    assert_eq!(dir.read("agent.out.cwd").trim(), wt);

    // herdr refuses: said; nothing left behind.
    std::fs::write(dir.path("herdr-fail"), "").unwrap();
    app.message = None;
    press(&mut app, "a\n");
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert_eq!(
        message(&app),
        "Could not open the agent in a new herdr tab: herdr exited with code 1: workspace w7 not found"
    );
    assert!(tab_scripts().is_empty(), "{:?}", tab_scripts());
}

/// `dash.launcher.type` names a terminal the dashboard does not run in: said before the brief, nothing runs. `inline`,
/// in herdr: the agent takes the dashboard's terminal, as before.
#[test]
fn a_named_terminal_that_is_not_there() {
    let dir = Dir::new("open-named");
    let mut app = app(&dir);
    app.tools.path = Some(fake_herdr(&dir).into_os_string());
    app.tools.term = gh_pr_review_dash::tab::TermContext { herdr: true, ..Default::default() };
    app.config.launcher.kind = gh_pr_review_dash::config::LauncherType::Tmux;
    press(&mut app, &format!("{ON_813}a\n"));
    assert!(app.dialog.is_none() && app.effects.is_empty() && app.handover.is_none());
    assert_eq!(message(&app), "dash.launcher.type is tmux, but the dashboard does not run in tmux ($TMUX is not set)");
    assert!(!dir.path("state").exists(), "a brief was written");

    app.config.launcher.kind = gh_pr_review_dash::config::LauncherType::Inline;
    app.message = None;
    let mut screen = TestScreen::new();
    press(&mut app, "a");
    assert!(!screen.draw(&mut app).contains("It opens in"));
    press(&mut app, "\n");
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert!(app.handover.is_some(), "{}", message(&app));
    assert!(!dir.path("herdr.0").exists(), "herdr was not asked");
}

/// tmux, and the template `dash.launcher.agent`: one command opens the tab, given the script to run (`sh '<script>'`); with
/// `--fixtures` (no CLI) the script goes to the worktree itself.
#[test]
fn ask_an_agent_in_a_new_tmux_window_or_a_launcher_template() {
    let _scripts = TAB_SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = Dir::new("tmux");
    let mut app = app(&dir);
    let bin = dir.path("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let d = dir.0.display().to_string().replace('\'', r"'\''");
    // The fake tmux answers the pane's window as tmux does (`display-message`: `$1:2` for `%4`), and refuses a pane as
    // `new-window`'s target, as tmux does; else logs its arguments and runs the last two: `sh <script>`.
    let tmux = format!(
        r#"#!/bin/sh
if [ "$1" = display-message ]; then [ "$4" = %4 ] && echo '$1:2'; exit; fi
case " $* " in *" -t %"*) echo "can't specify pane here" >&2; exit 1 ;; esac
printf '%s\n' "$@" >'{d}/tmux.args'
shift $(($# - 2))
cd /
"$@" </dev/null
"#
    );
    std::fs::write(bin.join("tmux"), tmux).unwrap();
    std::fs::set_permissions(bin.join("tmux"), std::fs::Permissions::from_mode(0o755)).unwrap();
    app.tools.path = Some(format!("{}:/usr/bin:/bin", bin.display()).into());
    app.tools.term =
        gh_pr_review_dash::tab::TermContext { tmux: true, tmux_pane: Some("%4".into()), ..Default::default() };
    let agent = dir.fake("agent", 0, false);
    app.config.agent.command = format!("{} {{number}}", actions::shell_quote(&agent.display().to_string()));
    press(&mut app, &format!("{ON_813}a\n"));
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert!(message(&app).starts_with("The agent is open in a new tmux window: "), "{}", message(&app));
    let wt = dir.path("worktree").display().to_string();
    let args = dir.read("tmux.args");
    assert!(args.starts_with(&format!("new-window\n-a\n-t\n$1:2\n-c\n{wt}\n-n\nagent widgets#813\nsh\n")), "{args}");
    assert_eq!(dir.read("agent.out.args"), "813\n");
    assert_eq!(dir.read("agent.out.cwd").trim(), wt, "the script goes to the worktree");

    // The agent template, before tmux: its placeholders, the agent's too, from the environment.
    std::fs::remove_file(dir.path("agent.out.args")).unwrap();
    app.config.launcher.agent =
        Some(format!("printf '%s\\n' {{title}} {{cwd}} {{number}} >'{d}/tab.args'; eval {{cmd}} </dev/null"));
    app.message = None;
    press(&mut app, "a\n");
    pump(&mut app, &fixtures(), |a| a.handover.is_some() || a.message.is_some());
    assert!(message(&app).starts_with("The agent is open in a new tab (dash.launcher.agent): "), "{}", message(&app));
    assert_eq!(dir.read("tab.args"), format!("agent widgets#813\n{wt}\n813\n"));
    assert_eq!(dir.read("agent.out.args"), "813\n");
}

/// A dashboard PATH that is not UTF-8 (valid on Unix) can't go in the tab's script: `a` says so at once, rather than
/// the tab using its server's PATH; no brief is written, nothing opens.
#[test]
fn a_path_that_is_not_utf8_is_said() {
    use std::os::unix::ffi::OsStringExt;
    let _scripts = TAB_SCRIPTS.lock().unwrap_or_else(|e| e.into_inner());
    let dir = Dir::new("path-utf8");
    let mut app = app(&dir);
    let bin = fake_herdr(&dir);
    let mut path = format!("{}:/usr/bin:/bin:/opt/", bin.display()).into_bytes();
    path.push(0xff);
    app.tools.path = Some(std::ffi::OsString::from_vec(path));
    app.tools.term = gh_pr_review_dash::tab::TermContext { herdr: true, ..Default::default() };
    press(&mut app, &format!("{ON_813}a\n"));
    assert!(app.dialog.is_none() && app.handover.is_none() && app.effects.is_empty(), "{:?}", app.effects);
    assert_eq!(
        message(&app),
        "Could not open the agent in a new herdr tab: the dashboard's PATH is not UTF-8 (dash.launcher.type \"inline\" \
         runs it here)"
    );
    assert!(!dir.path("state").exists(), "a brief was written");
    assert!(!dir.path("herdr.0").exists(), "herdr was not asked");
}
