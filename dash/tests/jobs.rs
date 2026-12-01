//! Jobs end to end, through the real launcher, with a fake `gh` and `gh-pr-review` (`tests/fake-gh-pr-review.sh`)
//! that prints fixtures, sleeps, writes a log and exits with a chosen code: `r` and `p` with their loop check and
//! dialog, a job's end (toast and refresh), the queue, `K`, a job that outlives the dashboard, a lost job, the account a
//! round posts as.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use gh_pr_review_dash::Event;
use gh_pr_review_dash::app::{App, View};
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::Config;
use gh_pr_review_dash::jobs::{JobKind, JobRecord, JobState};
use gh_pr_review_dash::jobs_app::{Dialog, unix_now};
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::launcher::Store;
use gh_pr_review_dash::theme::{Mode, Theme};
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

const URL1: &str = "https://github.com/o/r/pull/1";

fn status(rounds: &str, label: &str) -> String {
    format!(
        r#"{{"schema":1,"generated_at":"2026-11-26T09:00:00Z","accounts":[{{"host":"github.com","user":"me","ok":true}}],
        "prs":[
        {{"key":"github.com/o/r#1","url":"{URL1}","account":"me","turn":{{"who":"me"}},"label":"{label}","rounds":{rounds}}},
        {{"key":"github.com/o/r#2","url":"https://github.com/o/r/pull/2","account":"me","turn":{{"who":"me"}},"label":"new"}}]}}"#
    )
}

const TWO_ROUNDS: &str =
    r#"[{"round":1,"blocking":6,"at":"2026-01-01T00:00:00Z"},{"round":2,"blocking":4,"at":"2026-01-02T00:00:00Z"}]"#;
/// Round 3 posted when the fake job ends (`@NOW@`).
const THREE_ROUNDS: &str = r#"[{"round":1,"blocking":6,"at":"2026-01-01T00:00:00Z"},
    {"round":2,"blocking":4,"at":"2026-01-02T00:00:00Z"},{"round":3,"blocking":2,"at":"@NOW@"}]"#;

/// A test's folder: the fake gh and its answers, and the state folder.
struct Fake(PathBuf);

impl Fake {
    fn new(name: &str) -> Fake {
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-jobs-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let gh = dir.join("gh");
        std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake-gh-pr-review.sh"), &gh).unwrap();
        std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
        let fake = Fake(dir);
        fake.set("status.json", &status(TWO_ROUNDS, "early"));
        fake.set("status-after.json", &status(THREE_ROUNDS, "converging"));
        fake.set("check.json", r#"{"next_round":3,"label":"early","series":[6,4],"decision":"run","reason":null}"#);
        fake
    }

    fn set(&self, name: &str, text: &str) {
        std::fs::write(self.0.join(name), text).unwrap();
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.0.join(name)).unwrap_or_default()
    }

    fn source(&self) -> Source {
        Source::Cli(vec![self.0.join("gh").display().to_string(), "pr-review".into()])
    }

    fn store(&self) -> Store {
        Store::open(self.0.join("state/jobs")).unwrap()
    }

    /// A dashboard on the fake, started, with jobs on.
    fn app(&self, config: Config) -> App {
        let mut app = App::new(config, Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
        app.now = unix_now();
        app.start();
        let Source::Cli(argv) = self.source() else { unreachable!() };
        app.enable_jobs(self.store(), argv);
        app
    }

    /// The job calls the fake saw (not status, show or the loop check).
    fn job_calls(&self) -> Vec<String> {
        self.read("calls")
            .lines()
            .filter(|l| !l.starts_with("status") && !l.starts_with("show") && !l.contains("--check"))
            .map(str::to_string)
            .collect()
    }
}

impl Drop for Fake {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Runs the app's effects in worker threads and feeds it their answers and ticks until `done`, for at most 15 s.
struct Loop {
    source: Source,
    tx: mpsc::Sender<Event>,
    rx: mpsc::Receiver<Event>,
}

impl Loop {
    fn new(fake: &Fake) -> Loop {
        let (tx, rx) = mpsc::channel();
        Loop { source: fake.source(), tx, rx }
    }

    fn until(&self, app: &mut App, what: &str, done: impl Fn(&App) -> bool) {
        let until = Instant::now() + Duration::from_secs(15);
        while !done(app) {
            assert!(Instant::now() < until, "not {what} in 15 s");
            for effect in app.effects.drain(..) {
                cli::spawn(&self.source, effect, self.tx.clone());
            }
            if let Ok(Event::Worker(msg)) = self.rx.recv_timeout(Duration::from_millis(20)) {
                app.on_worker(msg);
            }
            app.now = unix_now();
            app.tick(Instant::now());
        }
    }

    /// Up to the first `status --json` answered.
    fn started(&self, app: &mut App) {
        self.until(app, "refreshed", |a| !a.refreshing && a.status.is_some());
    }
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

fn toasts(app: &App) -> Vec<String> {
    app.toasts.iter().map(|t| t.toast.text.clone()).collect()
}

fn job_state(app: &App, key: &str) -> Option<JobState> {
    app.jobs.jobs.iter().rev().find(|j| j.record.pr == key).map(|j| j.state)
}

fn launch_dialog(app: &App) -> bool {
    matches!(app.dialog, Some(Dialog::Launch(_)))
}

/// Whether the process `pid` is gone, within 3 seconds.
fn gone(pid: &str) -> bool {
    for _ in 0..150 {
        if !Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = Command::new("kill").args(["-9", pid]).status();
    false
}

/// `r`: the loop check, the dialog with the exact command, then the job; its end refreshes the status, and the
/// toast's numbers come from the status read after it.
#[test]
fn a_round_ends_with_a_toast_from_the_refreshed_status() {
    let fake = Fake::new("round");
    let mut app = fake.app(Config::default());
    let l = Loop::new(&fake);
    l.started(&mut app);
    assert_eq!(app.selected.as_deref(), Some("github.com/o/r#1"));
    press(&mut app, "r");
    assert!(matches!(app.dialog, Some(Dialog::Checking { .. })));
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    let argv = app.launch_argv(launch);
    assert_eq!(&argv[2..], [URL1, "-y", "-u", "me"]);
    press(&mut app, "\n");
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Running));
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Round 3 posted · #1 · blocking 2 (was 4) · converging"]);
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Done));
    assert_eq!(fake.job_calls(), [format!("{URL1} -y -u me")]);
    // The files: the record (shown), the log, the exit code.
    let store = fake.store();
    let [record] = &store.records()[..] else { panic!("{:?}", store.records()) };
    assert!(record.notified);
    assert_eq!((record.kind, record.argv[2..].join(" ")), (JobKind::Round, format!("{URL1} -y -u me")));
    assert_eq!(store.exit(&record.id).unwrap().0.trim(), "0");
    let log = std::fs::read_to_string(store.file(&record.id, "log")).unwrap();
    assert!(log.contains("reading the diff") && log.ends_with("done: exit 0\n"), "{log}");
    // The detail of the PR is read again for the new list.
    assert_eq!(app.status.as_ref().unwrap().find("github.com/o/r#1").unwrap().rounds.len(), 3);
}

/// A loop-check stop (3) and no new commits (5): the dialog says so, Cancel is the default, and "run anyway" runs the
/// job with `--force-round`. A preview runs with `--no-post`.
#[test]
fn a_stop_or_nothing_new_offers_force_round() {
    let fake = Fake::new("force");
    fake.set(
        "check.json",
        r#"{"next_round":3,"label":"churning","series":[6,7],"decision":"stop","reason":"two churning rounds","suggestion":"Split the PR"}"#,
    );
    fake.set("check.code", "3");
    let mut app = fake.app(Config::default());
    let l = Loop::new(&fake);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    assert!(app.dialog.is_none());
    assert!(app.jobs.jobs.is_empty(), "enter on the default button cancels");

    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert!(launch.forced());
    assert_eq!(app.launch_argv(launch).last().map(String::as_str), Some("--force-round"));
    press(&mut app, "y");
    l.until(&mut app, "done", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Done));

    fake.set("check.code", "5");
    fake.set("job.code", "5");
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\t\n");
    l.until(&mut app, "the preview ended", |a| toasts(a).len() == 2);
    assert_eq!(toasts(&app)[1], "#1 · no new commits since round 3");
    assert_eq!(
        fake.job_calls(),
        [format!("{URL1} -y -u me --force-round"), format!("{URL1} -y -u me --no-post --force-round")]
    );
}

/// At most `dash.max_jobs` run; more wait, first in first out; one job per PR.
#[test]
fn the_queue_and_one_job_per_pr() {
    let fake = Fake::new("queue");
    fake.set("job.sleep", "1");
    fake.set("job.code", "1");
    let mut app = fake.app(Config { max_jobs: 1, ..Config::default() });
    let l = Loop::new(&fake);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    // The same PR again: refused, without a loop check.
    press(&mut app, "p");
    assert!(app.dialog.is_none());
    assert_eq!(app.message.as_ref().unwrap().text, "r#1 already has a round running");
    press(&mut app, "j");
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Queued));
    assert_eq!((app.jobs.running(), app.jobs.queued()), (1, 1));
    l.until(&mut app, "the first ended", |a| job_state(a, "github.com/o/r#1") != Some(JobState::Running));
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Failed(Some(1))));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Running));
    l.until(&mut app, "both ended", |a| a.jobs.running() + a.jobs.queued() == 0);
    assert_eq!(toasts(&app), ["Review of #1 failed · see the log", "Preview of #2 failed · see the log"]);
}

/// `K` in the Jobs view stops a running job with its whole process group: nothing of it is left.
#[test]
fn stopping_a_job_stops_its_whole_group() {
    let fake = Fake::new("stop");
    fake.set("job.sleep", "30");
    fake.set("with-child", "");
    let mut app = fake.app(Config::default());
    let l = Loop::new(&fake);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    let until = Instant::now() + Duration::from_secs(10);
    while fake.read("child.pid").is_empty() {
        assert!(Instant::now() < until, "the job's child did not start");
        std::thread::sleep(Duration::from_millis(20));
    }
    let wrapper = app.jobs.jobs[0].record.pid.to_string();
    let (job, child) = (fake.read("job.pid").trim().to_string(), fake.read("child.pid").trim().to_string());
    press(&mut app, "J");
    assert_eq!(app.view, View::Jobs);
    press(&mut app, "K");
    assert!(matches!(app.dialog, Some(Dialog::StopJob { .. })));
    press(&mut app, "\n");
    l.until(&mut app, "stopped", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Stopped));
    assert_eq!(toasts(&app), ["Stopped the round of #1"]);
    for (what, pid) in [("wrapper", &wrapper), ("job", &job), ("child", &child)] {
        assert!(gone(pid), "the {what} {pid} is still running");
    }
    // c clears it, with its files.
    press(&mut app, "c");
    assert!(app.jobs.jobs.is_empty());
    assert!(fake.store().records().is_empty());
    assert_eq!(std::fs::read_dir(fake.store().dir()).unwrap().count(), 0);
}

/// A job outlives the dashboard that started it (asked on quit); the next one reads its files and shows its end once,
/// after a status read since; the one after that shows nothing.
#[test]
fn a_job_that_outlives_the_dashboard_shows_its_end_once() {
    let fake = Fake::new("outlive");
    fake.set("job.sleep", "1");
    {
        let mut app = fake.app(Config::default());
        let l = Loop::new(&fake);
        l.started(&mut app);
        press(&mut app, "r");
        l.until(&mut app, "checked", launch_dialog);
        press(&mut app, "\nq");
        assert!(matches!(app.dialog, Some(Dialog::Quit { .. })));
        press(&mut app, "y");
        assert!(app.should_quit);
    }
    let store = fake.store();
    let id = store.records()[0].id.clone();
    let until = Instant::now() + Duration::from_secs(10);
    while store.exit(&id).is_none() {
        assert!(Instant::now() < until, "the job did not end");
        std::thread::sleep(Duration::from_millis(50));
    }
    let mut app = fake.app(Config::default());
    let l = Loop::new(&fake);
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Round 3 posted · #1 · blocking 2 (was 4) · converging"]);
    assert!(store.records()[0].notified);
    // Once: the next dashboard lists it, done, and says nothing.
    let mut app = fake.app(Config::default());
    l.started(&mut app);
    for _ in 0..5 {
        app.tick(Instant::now());
    }
    assert!(app.toasts.is_empty());
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Done));
    assert!(!app.refreshing && app.effects.is_empty(), "no refresh for a job already shown");
}

/// A job whose process is gone and that left no exit file is lost, and says so.
#[test]
fn a_job_gone_without_an_exit_file_is_lost() {
    let fake = Fake::new("lost");
    let store = fake.store();
    let mut dead = Command::new("true").spawn().unwrap();
    dead.wait().unwrap();
    let record = JobRecord {
        id: "1-2-3".into(),
        kind: JobKind::Preview,
        pr: "github.com/o/r#2".into(),
        url: "https://github.com/o/r/pull/2".into(),
        account: Some("me".into()),
        login: Some("me".into()),
        argv: vec!["gh".into(), "pr-review".into()],
        started_at: unix_now() - 60,
        pid: dead.id(),
        pgid: dead.id(),
        stop_requested: false,
        notified: false,
    };
    store.save(&record).unwrap();
    let mut app = fake.app(Config::default());
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Lost));
    let l = Loop::new(&fake);
    l.started(&mut app);
    assert_eq!(toasts(&app), ["Lost the preview of #2: it ended without an exit code · see the log"]);
    assert!(store.records()[0].notified);
}

/// A GHE PR whose listing account gh does not store on that host: the check falls back to the account gh uses there,
/// and the dialog names that account (not the one asked for); the job runs without `-u`, as that same account. When gh
/// can't say who that is, no round starts.
#[test]
fn the_dialog_names_the_account_the_round_posts_as() {
    let fake = Fake::new("ghe");
    let url = "https://ghe.example.com/o/r/pull/7";
    fake.set(
        "status.json",
        &format!(
            r#"{{"schema":1,"accounts":[{{"host":"ghe.example.com","user":"gm","ok":true}}],
            "prs":[{{"key":"ghe.example.com/o/r#7","url":"{url}","account":"gm","turn":{{"who":"me"}},"label":"new"}}]}}"#
        ),
    );
    fake.set("nologin.gm", "");
    std::fs::remove_file(fake.0.join("status-after.json")).unwrap();
    fake.set("active.ghe.example.com", "gm-bot\n");
    fake.set("active.github.com", "someone-else\n");
    let mut app = fake.app(Config::default());
    let l = Loop::new(&fake);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let mut term = ratatui::Terminal::new(ratatui::backend::TestBackend::new(160, 45)).unwrap();
    term.draw(|f| gh_pr_review_dash::ui::draw(f, &mut app)).unwrap();
    let buf = term.backend().buffer();
    let screen: String = (0..buf.area.height)
        .map(|y| (0..buf.area.width).map(|x| buf[(x, y)].symbol()).collect::<String>() + "\n")
        .collect();
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    let answer = launch.check.as_ref().unwrap();
    assert_eq!((answer.login.as_str(), answer.host.as_str()), ("gm-bot", "ghe.example.com"));
    assert_eq!(answer.account, None);
    let argv = app.launch_argv(launch);
    assert_eq!(&argv[2..], [url, "-y"]);
    assert!(screen.contains("gm-bot on ghe.example.com"), "the dialog does not name the account:\n{screen}");
    assert!(screen.contains("gh stores no login for gm there"), "{screen}");
    press(&mut app, "\n");
    l.until(&mut app, "done", |a| job_state(a, "ghe.example.com/o/r#7") == Some(JobState::Done));
    assert_eq!(fake.read("posted-as"), "gm-bot\n", "the job ran as another account than the dialog named");
    assert_eq!(fake.store().records()[0].login.as_deref(), Some("gm-bot"));
    // gh can't say who it would be: no round.
    std::fs::remove_file(fake.0.join("active.ghe.example.com")).unwrap();
    l.until(&mut app, "refreshed", |a| !a.refreshing);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    let err = launch.check.as_ref().unwrap_err();
    assert!(err.contains("can't tell which account gh uses on ghe.example.com"), "{err}");
    assert_eq!(app.dialog.as_ref().unwrap().buttons().len(), 1, "only Close");
}
