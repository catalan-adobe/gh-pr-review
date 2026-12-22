//! Jobs end to end, through the jobs worker and the real launcher, with a fake `gh` and `gh-pr-review`
//! (`tests/fake-gh-pr-review.sh`) that prints fixtures, sleeps, writes a log and exits with a chosen code: `r` and `p`
//! with their loop check and dialog, a job's end (toast and refresh), the queue, `K`, a job that outlives the dashboard,
//! a lost job; a slow jobs folder, a reused PID, the account a round posts as, a quit during a stop, two dashboards on
//! one folder, taking a job off the queue, toasts that wait their turn, a folder that can't be cleared.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use gh_pr_review_dash::Event;
use gh_pr_review_dash::app::{App, View};
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::Config;
use gh_pr_review_dash::jobs::{JobKind, JobRecord, JobState};
use gh_pr_review_dash::jobs_app::{Dialog, unix_now};
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::launcher::{self, Store};
use gh_pr_review_dash::theme::{Mode, Theme};
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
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
        Fake::at(dir, true)
    }

    fn at(dir: PathBuf, fresh: bool) -> Fake {
        if fresh {
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let gh = dir.join("gh");
            std::fs::copy(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake-gh-pr-review.sh"), &gh).unwrap();
            std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let fake = Fake(dir);
        if fresh {
            fake.set("status.json", &status(TWO_ROUNDS, "early"));
            fake.set("status-after.json", &status(THREE_ROUNDS, "converging"));
            fake.set("check.json", r#"{"next_round":3,"label":"early","series":[6,4],"decision":"run","reason":null}"#);
        }
        fake
    }

    fn set(&self, name: &str, text: &str) {
        std::fs::write(self.0.join(name), text).unwrap();
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.0.join(name)).unwrap_or_default()
    }

    fn argv(&self) -> Vec<String> {
        vec![self.0.join("gh").display().to_string(), "pr-review".into()]
    }

    fn source(&self) -> Source {
        Source::Cli(self.argv())
    }

    fn jobs_dir(&self) -> PathBuf {
        self.0.join("state/jobs")
    }

    fn store(&self) -> Store {
        Store::open(self.jobs_dir()).unwrap()
    }

    /// A dashboard on the fake, started, with jobs on: its workers answer on `l`.
    fn app(&self, config: Config, l: &Loop) -> App {
        self.app_in_jobs_dir(config, l, self.jobs_dir())
    }

    fn app_in_jobs_dir(&self, config: Config, l: &Loop, jobs_dir: PathBuf) -> App {
        let mut app = App::new(config, Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
        app.now = unix_now();
        app.start();
        app.enable_jobs(jobs_dir, self.argv(), l.tx.clone());
        app
    }

    /// The job calls the fake saw (not status, show, the inbox, reading a preview or the loop check).
    fn job_calls(&self) -> Vec<String> {
        self.read("calls")
            .lines()
            .filter(|l| {
                !l.starts_with("status")
                    && !l.starts_with("show")
                    && !l.contains("--check")
                    && *l != "--default-model"
                    && *l != "shepherd inbox --json"
                    && (!l.starts_with("preview ") || l.contains(" --post "))
            })
            .map(str::to_string)
            .collect()
    }

    /// Waits for the file `name` to have a line.
    fn wait_for(&self, name: &str) -> String {
        wait("the file ".to_string() + name, || self.read(name).ends_with('\n'));
        self.read(name).trim().to_string()
    }
}

impl Drop for Fake {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn wait(what: impl std::fmt::Display, cond: impl Fn() -> bool) {
    let until = Instant::now() + Duration::from_secs(15);
    while !cond() {
        assert!(Instant::now() < until, "not {what} in 15 s");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// The event loop of a test: runs the app's effects in worker threads, feeds it their answers, the jobs worker's
/// messages and ticks, and draws it (as the dashboard does after each batch of events) until `done`, for at most 15 s.
struct Loop {
    source: Source,
    tx: mpsc::Sender<Event>,
    rx: mpsc::Receiver<Event>,
    term: std::cell::RefCell<Terminal<TestBackend>>,
}

impl Loop {
    fn new(fake: &Fake) -> Loop {
        let (tx, rx) = mpsc::channel();
        let term = std::cell::RefCell::new(Terminal::new(TestBackend::new(160, 45)).unwrap());
        Loop { source: fake.source(), tx, rx, term }
    }

    fn step(&self, app: &mut App) {
        for effect in app.effects.drain(..) {
            cli::spawn(&self.source, effect, self.tx.clone());
        }
        if let Ok(Event::Worker(msg)) = self.rx.recv_timeout(Duration::from_millis(20)) {
            app.on_worker(msg);
        }
        app.now = unix_now();
        app.tick(Instant::now());
        self.draw(app);
    }

    fn draw(&self, app: &mut App) {
        self.term.borrow_mut().draw(|f| gh_pr_review_dash::ui::draw(f, app)).unwrap();
    }

    fn until(&self, app: &mut App, what: &str, done: impl Fn(&App) -> bool) {
        let until = Instant::now() + Duration::from_secs(15);
        while !done(app) {
            assert!(Instant::now() < until, "not {what} in 15 s");
            self.step(app);
        }
    }

    /// Up to the first `status --json` answered.
    fn started(&self, app: &mut App) {
        self.until(app, "refreshed", |a| !a.refreshing && a.status.is_some());
    }

    /// The screen's text, row by row.
    fn screen(&self) -> String {
        let term = self.term.borrow();
        let buf = term.backend().buffer();
        let mut out = String::new();
        for y in 0..buf.area.height {
            for x in 0..buf.area.width {
                out.push_str(buf[(x, y)].symbol());
            }
            out.push('\n');
        }
        out
    }

    /// Runs the loop for `d`.
    fn idle(&self, app: &mut App, d: Duration) {
        let until = Instant::now() + d;
        while Instant::now() < until {
            self.step(app);
        }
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

fn message(app: &App) -> String {
    app.message.as_ref().map(|m| m.text.clone()).unwrap_or_default()
}

fn job_state(app: &App, key: &str) -> Option<JobState> {
    app.jobs.jobs.iter().rev().find(|j| j.record.pr == key).map(|j| j.state)
}

fn launch_dialog(app: &App) -> bool {
    matches!(app.dialog, Some(Dialog::Launch(_)))
}

fn running(key: &'static str) -> impl Fn(&App) -> bool {
    move |a| job_state(a, key) == Some(JobState::Running)
}

/// Whether the process `pid` is gone, within 3 seconds.
fn gone(pid: &str) -> bool {
    for _ in 0..150 {
        if !alive(pid) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let _ = Command::new("kill").args(["-9", pid]).status();
    false
}

fn alive(pid: &str) -> bool {
    Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success()
}

/// A record of a job started before this dashboard, by hand.
fn record(id: &str, pr: u32, kind: JobKind, pid: u32) -> JobRecord {
    JobRecord {
        id: id.into(),
        kind,
        pr: format!("github.com/o/r#{pr}"),
        url: format!("https://github.com/o/r/pull/{pr}"),
        account: Some("me".into()),
        login: Some("me".into()),
        argv: vec!["gh".into(), "pr-review".into()],
        source_preview: None,
        started_at: unix_now() - 60,
        pid,
        pgid: pid,
        proc_start: None,
        stop_requested: false,
        notified: false,
        external: false,
        has_preview: false,
    }
}

/// A process that is gone: its PID names nothing now (most likely).
fn dead_pid() -> u32 {
    let mut dead = Command::new("true").spawn().unwrap();
    dead.wait().unwrap();
    dead.id()
}

/// `r`: the loop check, the dialog with the exact command, then the job; its end refreshes the status, and the
/// toast's numbers come from the status read after it.
#[test]
fn a_round_ends_with_a_toast_from_the_refreshed_status() {
    let fake = Fake::new("round");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    assert_eq!(app.selected.as_deref(), Some("github.com/o/r#1"));
    press(&mut app, "r");
    assert!(matches!(app.dialog, Some(Dialog::Checking { .. })));
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    let argv = app.launch_argv(launch);
    assert_eq!(&argv[2..], [URL1, "-y", "-u", "me", "--no-merge-notice"]);
    press(&mut app, "\n");
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Round 3 posted · #1 · blocking 2 (was 4) · converging"]);
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Done));
    assert_eq!(fake.job_calls(), [format!("{URL1} -y -u me --no-merge-notice")]);
    // The files: the record (shown), the log, the exit code.
    let store = fake.store();
    wait("marked shown", || store.records().first().is_some_and(|r| r.notified));
    let [record] = &store.records()[..] else { panic!("{:?}", store.records()) };
    assert_eq!(
        (record.kind, record.argv[2..].join(" ")),
        (JobKind::Round, format!("{URL1} -y -u me --no-merge-notice"))
    );
    assert_eq!(record.login.as_deref(), Some("me"));
    assert_eq!(store.exit(&record.id).unwrap().0.trim(), "0");
    let log = std::fs::read_to_string(store.file(&record.id, "log")).unwrap();
    assert!(log.contains("reading the diff") && log.ends_with("done: exit 0\n"), "{log}");
    // The detail of the PR is read again for the new list.
    assert_eq!(app.status.as_ref().unwrap().find("github.com/o/r#1").unwrap().rounds.len(), 3);
}

/// The inbox after a shepherd job: one loop-check draft for PR 1, made when the job ends (`@NOW@`).
const INBOX_AFTER: &str = r#"{"schema":1,"proposals":[{"id":"r-1-x","key":"github.com/o/r#1","url":"https://github.com/o/r/pull/1",
    "account":{"host":"github.com","user":"me"},"action":"comment.loop-check","reason":"churning","created_at":"@NOW@",
    "state":"pending","md_path":null}]}"#;

/// `s`: the shepherd on the PR as a job, as the PR's account, with dash.model; no dialog (it posts nothing). Its end
/// reads the inbox again, and the toast names the draft it made; nothing to do, or a failure, says so. One job per PR,
/// whatever its kind.
#[test]
fn the_shepherd_runs_as_a_job() {
    let fake = Fake::new("shepherd");
    fake.set("inbox-after.json", INBOX_AFTER);
    fake.set("job.sleep", "0.3");
    let l = Loop::new(&fake);
    let config = Config { model: Some("github-copilot/claude-sonnet-5".into()), ..Config::default() };
    let mut app = fake.app(config, &l);
    l.started(&mut app);
    assert_eq!(app.inbox.count(), 0);
    press(&mut app, "s");
    assert!(app.dialog.is_none());
    l.until(&mut app, "running", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Running));
    // One job per PR: no round, no second shepherd, while it runs.
    press(&mut app, "s");
    assert!(app.message.as_ref().is_some_and(|m| m.error && m.text == "r#1 already has a shepherd running"));
    app.message = None;
    press(&mut app, "r");
    assert!(
        app.dialog.is_none() && app.message.as_ref().is_some_and(|m| m.text == "r#1 already has a shepherd running")
    );
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Shepherd #1: 1 draft · comment.loop-check"]);
    assert_eq!(app.inbox.count(), 1, "the inbox read after it");
    assert_eq!(fake.job_calls(), [format!("shepherd --pr {URL1} -u me --model github-copilot/claude-sonnet-5")]);
    let store = fake.store();
    let [record] = &store.records()[..] else { panic!("{:?}", store.records()) };
    assert_eq!((record.kind, record.login.as_deref()), (JobKind::Shepherd, Some("me")));

    // Nothing new: the draft it made before is not this run's.
    let _ = std::fs::remove_file(fake.0.join("inbox-after.json"));
    press(&mut app, "s");
    l.until(&mut app, "toasted", |a| a.toasts.len() == 2);
    assert_eq!(toasts(&app)[1], "Shepherd #1: nothing to do");
    // A failure.
    fake.set("job.code", "1");
    press(&mut app, "s");
    l.until(&mut app, "toasted", |a| a.toasts.len() == 3);
    assert_eq!(toasts(&app)[2], "Shepherd #1 failed · see the log");
}

/// A pending draft for PR 1: one comment, at the revision `rv1`.
fn draft_inbox() -> String {
    format!(
        r#"{{"schema":1,"proposals":[{{"id":"r-1-261126T091200","key":"github.com/o/r#1","url":"{URL1}",
        "account":{{"host":"github.com","user":"me"}},"action":"comment.loop-check","reason":"churning",
        "created_at":"2026-11-26T09:12:00Z","state":"pending","md_path":"/x.md","risk":"low","revision":"rv1",
        "preview":[{{"kind":"comment","target":"github.com/o/r#1",
        "body":"Hello **1**\n\n<!-- gh-pr-review shepherd id=r-1-261126T091200 -->"}}]}}]}}"#
    )
}

/// `A` in the inbox: the confirm, then `shepherd approve <id> --revision <revision> -y` (not a job); its line on the
/// message line, the inbox read again. A stale draft: the CLI's reason, in red, and the inbox read again too.
#[test]
fn approve_runs_the_cli_and_reads_the_inbox_again() {
    let fake = Fake::new("approve");
    fake.set("inbox.json", &draft_inbox());
    fake.set("shepherd.out", "Proposal r-1-261126T091200: comment.loop-check\nApplied r-1-261126T091200: https://github.com/o/r/pull/1#issuecomment-9\n");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    app.cli = Some(fake.argv());
    l.started(&mut app);
    l.until(&mut app, "the inbox read", |a| a.inbox.count() == 1);
    press(&mut app, "IA");
    assert!(matches!(app.dialog, Some(Dialog::Approve { .. })));
    l.step(&mut app);
    press(&mut app, "\n");
    assert!(app.dialog.is_none());
    // The draft is gone once approved: the inbox read after it.
    fake.set("inbox.json", r#"{"schema":1,"proposals":[]}"#);
    l.until(&mut app, "approved", |a| a.inbox.busy.is_none() && a.inbox.count() == 0);
    assert_eq!(
        app.message.as_ref().map(|m| m.text.as_str()),
        Some("Applied r-1-261126T091200: https://github.com/o/r/pull/1#issuecomment-9")
    );
    assert!(fake.read("calls").lines().any(|l| l == "shepherd approve r-1-261126T091200 --revision rv1 -y"));
    assert!(app.jobs.jobs.is_empty(), "not a job");

    // Stale.
    fake.set("inbox.json", &draft_inbox());
    fake.set("shepherd.code", "1");
    fake.set("shepherd.out", "");
    fake.set(
        "shepherd.err",
        "Not posted: the PR changed since the proposal (head). The proposal is stale: run gh pr-review shepherd --pr x again.\n",
    );
    press(&mut app, "R");
    l.until(&mut app, "the inbox read", |a| a.inbox.count() == 1 && !a.refreshing);
    press(&mut app, "A");
    l.step(&mut app);
    press(&mut app, "y");
    fake.set("inbox.json", r#"{"schema":1,"proposals":[]}"#);
    l.until(&mut app, "refused", |a| a.inbox.busy.is_none() && a.inbox.count() == 0);
    let m = app.message.as_ref().unwrap();
    assert!(m.error && m.text.starts_with("Not approved r-1-261126T091200: Not posted: the PR changed"), "{}", m.text);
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
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    assert!(app.dialog.is_none());
    l.idle(&mut app, Duration::from_millis(300));
    assert!(app.jobs.jobs.is_empty(), "enter on the default button cancels");

    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert!(launch.forced());
    assert_eq!(&app.launch_argv(launch)[2..], [URL1, "-y", "-u", "me", "--force-round", "--no-merge-notice"]);
    press(&mut app, "y");
    l.until(&mut app, "done", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Done));

    fake.set("check.code", "5");
    fake.set("job.code", "5");
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    let preview_id = launch.id.clone();
    press(&mut app, "\t\n");
    l.until(&mut app, "the preview ended", |a| toasts(a).len() == 2);
    assert_eq!(toasts(&app)[1], "#1 · no new commits since round 3");
    assert_eq!(
        fake.job_calls(),
        [
            format!("{URL1} -y -u me --force-round --no-merge-notice"),
            format!("{URL1} -y -u me --no-post --force-round --preview-id {preview_id}"),
        ]
    );
}

/// The check's merge answer for a PR with conflicts (exit 8), its notice for bob, and whether bob was told.
fn not_mergeable_check(decision: &str, told: &str) -> String {
    format!(
        r#"{{"next_round":3,"label":"early","series":[6,4],"decision":"{decision}","reason":null,
        "merge":{{"verdict":"stop","reason":"conflicts","status":"DIRTY","mergeable":"CONFLICTING","head":"abc1234",
        "base":"main","branch":"feature","author":"bob",
        "notice":"<!-- gh-pr-review:merge-gate head=abc1234 reason=conflicts -->\n@bob This PR has merge conflicts with `main`.",
        "revision":"{rev}","told":"{told}"}}}}"#,
        rev = "a".repeat(64)
    )
}

/// GitHub can't merge the PR (the check exits 8): the dialog offers the notice it shows, posted by a `notice` job bound
/// to its revision, and no round; "Review anyway" runs the round past the merge check. Already told, or a preview:
/// nothing to post, Cancel the default.
#[test]
fn a_pr_that_cant_be_merged_offers_its_notice() {
    let fake = Fake::new("not-mergeable");
    fake.set("check.json", &not_mergeable_check("run", "no"));
    fake.set("check.code", "8");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);

    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert_eq!(launch.not_mergeable().and_then(|m| m.reason.as_deref()), Some("conflicts"));
    let rev = "a".repeat(64);
    assert_eq!(&app.notice_argv(launch).unwrap()[2..], ["notice", URL1, "-u", "me", "-y", "--revision", rev.as_str()]);
    assert_eq!(&app.launch_argv(launch)[2..], [URL1, "-y", "-u", "me", "--skip-merge-check"]);
    let buttons: Vec<&str> = app.dialog.as_ref().unwrap().buttons().iter().map(|b| b.0).collect();
    assert_eq!(buttons, ["Post notice", "Review anyway", "Cancel"]);
    press(&mut app, "\n");
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Notice on #1: the author is told"]);
    let job = app.jobs.jobs.last().unwrap();
    assert_eq!((job.record.kind, job.state), (JobKind::Notice, JobState::Done));

    // Review anyway: the round, past the merge check (and past a loop-check stop, which the check also says).
    fake.set("check.json", &not_mergeable_check("stop", "no"));
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\t\n");
    l.until(&mut app, "the round ended", |a| a.toasts.len() == 2);

    // Told already: no notice to post; Cancel is the default.
    fake.set("check.json", &not_mergeable_check("run", "yes"));
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let buttons: Vec<&str> = app.dialog.as_ref().unwrap().buttons().iter().map(|b| b.0).collect();
    assert_eq!(buttons, ["Review anyway", "Cancel"]);
    press(&mut app, "\n");
    assert!(app.dialog.is_none());

    // A preview posts nothing: "Preview anyway", Cancel the default.
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert!(app.notice_argv(launch).is_none());
    let buttons: Vec<&str> = app.dialog.as_ref().unwrap().buttons().iter().map(|b| b.0).collect();
    assert_eq!(buttons, ["Preview anyway", "Cancel"]);
    press(&mut app, "\n");
    assert!(app.dialog.is_none());
    l.idle(&mut app, Duration::from_millis(300));
    assert_eq!(
        fake.job_calls(),
        [
            format!("notice {URL1} -u me -y --revision {rev}"),
            format!("{URL1} -y -u me --force-round --skip-merge-check"),
        ]
    );
}

#[test]
fn read_a_review_preview_and_post_only_after_confirmation() {
    let fake = Fake::new("publish-preview");
    let url = "https://ghe.example.com/o/r/pull/1";
    for file in ["status.json", "status-after.json"] {
        fake.set(file, &fake.read(file).replace("github.com", "ghe.example.com"));
    }
    let revision = "f".repeat(64);
    fake.set(
        "saved-preview.json",
        &serde_json::json!({
            "account": "me", "decision": "comment", "head": "1".repeat(40), "revision": revision,
            "body": format!("### One saved review\nFirst detail.\rSecond detail.\n{}The end of the saved review.", "Finding from the saved review.\n".repeat(65)),
        })
        .to_string(),
    );
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "y");
    l.until(&mut app, "the preview finished", |a| a.jobs.jobs.iter().any(|j| j.has_saved_preview()));
    let id = app.jobs.jobs[0].id().to_string();
    assert_eq!(fake.job_calls(), [format!("{url} -y -u me --no-post --preview-id {id}")]);

    press(&mut app, "JP");
    let posting_dialog = |a: &App| matches!(a.dialog, Some(Dialog::PostPreview { .. }));
    l.until(&mut app, "saved text on screen", posting_dialog);
    assert!(l.screen().contains("One saved review"));
    assert!(l.screen().contains("As: me on ghe.example.com"));
    assert!(l.screen().contains("Review type: comment"));
    assert!(l.screen().contains(r"First detail.\rSecond detail."));
    press(&mut app, "\n");
    assert!(app.dialog.is_none(), "Enter defaults to Cancel");
    assert_eq!(fake.job_calls().len(), 1);

    press(&mut app, "\nP");
    assert_eq!(app.view, View::Log);
    l.until(&mut app, "saved text from the log", posting_dialog);
    press(&mut app, "y");
    assert!(posting_dialog(&app));
    let pages = app.dialog_view.rows;
    for _ in 0..pages {
        if app.dialog_view.seen_all {
            break;
        }
        press(&mut app, " ");
        l.draw(&mut app);
    }
    assert!(app.dialog_view.seen_all);
    assert!(l.screen().contains("The end of the saved review."));
    press(&mut app, "\t\n");
    l.until(&mut app, "publish job done", |a| {
        a.jobs.jobs.iter().any(|j| j.record.kind == JobKind::Publish && j.state == JobState::Done)
    });
    assert_eq!(fake.job_calls()[1], format!("preview {url} {id} --post --revision {revision} -u me -y"));
    assert!(!app.can_open_preview(), "the original preview log stops offering P");
    assert!(app.shutdown_jobs());

    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "both finished jobs restored", |a| a.jobs.jobs.len() == 2);
    press(&mut app, "J");
    let row = app.jobs.view_order().iter().position(|i| app.jobs.jobs[*i].id() == id).unwrap();
    press(&mut app, &"j".repeat(row));
    assert!(!app.can_open_preview(), "the original preview stays posted after restart");
    l.draw(&mut app);
    assert!(!l.screen().contains("read/post preview"));
    press(&mut app, "P");
    assert!(app.dialog.is_none());
    assert_eq!(message(&app), "This preview was already posted");
}

/// At most `dash.max_jobs` run; more wait, first in first out; one job per PR.
#[test]
fn the_queue_and_one_job_per_pr() {
    let fake = Fake::new("queue");
    fake.set("job.sleep", "1");
    fake.set("job.code", "1");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config { max_jobs: 1, ..Config::default() }, &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    // The same PR again, before the worker answered: refused, without a loop check.
    press(&mut app, "p");
    assert!(app.dialog.is_none());
    assert_eq!(message(&app), "r#1 already has a round starting");
    l.until(&mut app, "running", running("github.com/o/r#1"));
    press(&mut app, "p");
    assert!(app.dialog.is_none());
    assert_eq!(message(&app), "r#1 already has a round running");
    press(&mut app, "j");
    press(&mut app, "p");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "queued", |a| message(a).contains("queued"));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Queued));
    assert_eq!((app.jobs.running(), app.jobs.queued()), (1, 1));
    assert_eq!(message(&app), "The preview of #2 is queued: 1 jobs run (dash.max_jobs)");
    l.until(&mut app, "the first ended", |a| job_state(a, "github.com/o/r#1") != Some(JobState::Running));
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Failed(Some(1))));
    l.until(&mut app, "the second started", |a| job_state(a, "github.com/o/r#2") != Some(JobState::Queued));
    l.until(&mut app, "both ended", |a| a.jobs.running() + a.jobs.queued() == 0 && a.toasts.len() == 2);
    assert_eq!(toasts(&app), ["Review of #1 failed · see the log", "Preview of #2 failed · see the log"]);
}

/// `K` in the Jobs view stops a running job with its whole process group: nothing of it is left.
#[test]
fn stopping_a_job_stops_its_whole_group() {
    let fake = Fake::new("stop");
    fake.set("job.sleep", "30");
    fake.set("with-child", "");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    let child = fake.wait_for("child.pid");
    l.until(&mut app, "running", running("github.com/o/r#1"));
    let wrapper = app.jobs.jobs[0].record.pid.to_string();
    let job = fake.read("job.pid").trim().to_string();
    press(&mut app, "J");
    assert_eq!(app.view, View::Jobs);
    press(&mut app, "K");
    assert!(matches!(app.dialog, Some(Dialog::StopJob { queued: false, .. })));
    press(&mut app, "\n");
    l.until(&mut app, "stopped", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Stopped));
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Stopped the round of #1"]);
    for (what, pid) in [("wrapper", &wrapper), ("job", &job), ("child", &child)] {
        assert!(gone(pid), "the {what} {pid} is still running");
    }
    // c clears it, with its files.
    press(&mut app, "c");
    l.until(&mut app, "cleared", |a| message(a).starts_with("Cleared"));
    assert_eq!(message(&app), "Cleared 1 finished job");
    assert!(app.jobs.jobs.is_empty() && fake.store().records().is_empty());
    let left: Vec<_> = std::fs::read_dir(fake.store().dir())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|n| n != ".lock")
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// A job outlives the dashboard that started it (asked on quit); the next one reads its files and shows its end once,
/// after a status read since; the one after that shows nothing.
#[test]
fn a_job_that_outlives_the_dashboard_shows_its_end_once() {
    let fake = Fake::new("outlive");
    fake.set("job.sleep", "1");
    {
        let l = Loop::new(&fake);
        let mut app = fake.app(Config::default(), &l);
        l.started(&mut app);
        press(&mut app, "r");
        l.until(&mut app, "checked", launch_dialog);
        press(&mut app, "\n");
        l.until(&mut app, "running", running("github.com/o/r#1"));
        press(&mut app, "q");
        assert!(matches!(app.dialog, Some(Dialog::Quit { .. })));
        press(&mut app, "y");
        assert!(app.should_quit);
        assert!(app.shutdown_jobs());
    }
    let store = fake.store();
    let id = store.records()[0].id.clone();
    wait("the job's end", || store.exit(&id).is_some());
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Round 3 posted · #1 · blocking 2 (was 4) · converging"]);
    wait("marked shown", || store.records()[0].notified);
    // Once: the next dashboard lists it, done, and says nothing.
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "listed", |a| !a.jobs.jobs.is_empty());
    l.idle(&mut app, Duration::from_millis(500));
    assert!(app.toasts.is_empty());
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Done));
    assert!(!app.refreshing && app.effects.is_empty(), "no refresh for a job already shown");
}

/// A job whose process is gone and that left no exit file is lost, and says so.
#[test]
fn a_job_gone_without_an_exit_file_is_lost() {
    let fake = Fake::new("lost");
    let store = fake.store();
    store.save(&record("1-2-3", 2, JobKind::Preview, dead_pid())).unwrap();
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.until(&mut app, "lost", |a| job_state(a, "github.com/o/r#2") == Some(JobState::Lost));
    l.started(&mut app);
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Lost the preview of #2: it ended without an exit code · see the log"]);
    wait("marked shown", || store.records()[0].notified);
}

// ── review round 1 ──────────────────────────────────────────────────────────

/// The jobs folder's files block (a record that is a FIFO nobody writes: reading it waits): the jobs worker waits, the
/// keys and the drawing do not.
#[test]
fn a_blocking_jobs_folder_does_not_stall_the_keys_or_the_screen() {
    let fake = Fake::new("fifo");
    let dir = fake.jobs_dir();
    std::fs::create_dir_all(&dir).unwrap();
    let fifo = dir.join("1-1-1.json");
    assert!(Command::new("mkfifo").arg(&fifo).status().unwrap().success());
    let (done_tx, done_rx) = mpsc::channel();
    let fake_dir = fake.0.clone();
    let ui = std::thread::spawn(move || {
        let fake = Fake::at(fake_dir, false);
        let l = Loop::new(&fake);
        let mut app = fake.app(Config::default(), &l);
        let start = Instant::now();
        for keys in ["J", "j", "k", "\x1b", "j", "?", "\x1b", "J", "c", "\x1b"] {
            press(&mut app, keys);
            l.draw(&mut app);
            app.tick(Instant::now());
        }
        // `c`, `J`: commands the worker takes when it can; the screen goes on.
        let took = start.elapsed();
        done_tx.send(took).unwrap();
        // Keep the app (and its worker) until the FIFO is opened.
        std::thread::sleep(Duration::from_millis(500));
        std::mem::forget(fake);
    });
    let took = done_rx.recv_timeout(Duration::from_secs(5));
    // Let the worker go on: a writer opens the FIFO, writes nothing that reads as a record, and closes it.
    std::fs::OpenOptions::new().write(true).open(&fifo).unwrap();
    ui.join().unwrap();
    let took = took.expect("keys and drawing waited for the jobs folder");
    assert!(took < Duration::from_secs(1), "took {took:?}");
}

/// A record whose PID is another process's now (a process-group leader, as a wrapper is): restored, it is lost, not
/// running; `K` does nothing to it, and the other process is left alone. A record whose process can't be verified (no
/// start time) shows running while its PID is there, but `K` refuses to signal it: another dashboard started it.
#[test]
fn k_never_signals_a_process_it_cant_verify() {
    let fake = Fake::new("reused");
    let store = fake.store();
    let mut other = Command::new("sleep").arg("30").process_group(0).spawn().unwrap();
    let mut reused = record("1-1-1", 1, JobKind::Round, other.id());
    reused.proc_start = Some("Thu Jan  1 00:00:00 1970".into());
    store.save(&reused).unwrap();
    let mut unknown = record("1-1-2", 2, JobKind::Preview, other.id());
    unknown.proc_start = None;
    store.save(&unknown).unwrap();
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "restored", |a| a.jobs.jobs.len() == 2);
    l.until(&mut app, "lost", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Lost));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Running));
    // The Jobs view: the running one first, then the lost one.
    press(&mut app, "JjK");
    assert_eq!(message(&app), "That job has ended: c clears the finished jobs");
    assert!(app.dialog.is_none());
    press(&mut app, "kK");
    assert!(matches!(&app.dialog, Some(Dialog::StopJob { id, queued: false, .. }) if id == "1-1-2"));
    press(&mut app, "\n");
    l.until(&mut app, "refused", |a| message(a).contains("another dashboard session"));
    l.idle(&mut app, Duration::from_millis(300));
    assert!(other.try_wait().unwrap().is_none(), "the other process was signalled");
    assert!(!fake.store().records().iter().any(|r| r.stop_requested));
    other.kill().unwrap();
    other.wait().unwrap();
}

/// A job found at start (another dashboard session started it) is followed, but `K` sends it nothing, even when its
/// process is still its wrapper (the same PID, group and start time): this dashboard does not own it, so its group's
/// number could name another group by the time a signal is sent. The message names its process group, to stop it by
/// hand.
#[test]
fn k_refuses_a_job_another_dashboard_started() {
    let fake = Fake::new("restored-stop");
    let store = fake.store();
    let mut leader = Command::new("sleep").arg("30").process_group(0).spawn().unwrap();
    let pid = leader.id();
    let mut r = record("1-1-1", 1, JobKind::Round, pid);
    r.proc_start = Some(launcher::identify(pid).unwrap().unwrap().start);
    store.save(&r).unwrap();
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "running", running("github.com/o/r#1"));
    press(&mut app, "JK\n");
    l.until(&mut app, "refused", |a| message(a).contains("another dashboard session"));
    assert_eq!(
        message(&app),
        format!(
            "This job was started by another dashboard session (PID {pid}, process group {pid}); \
             stop it with `kill -TERM -{pid}` if it's still yours"
        )
    );
    l.idle(&mut app, Duration::from_millis(300));
    assert!(leader.try_wait().unwrap().is_none(), "the restored job's process was signalled");
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Running));
    assert!(!fake.store().records()[0].stop_requested);
    leader.kill().unwrap();
    leader.wait().unwrap();
}

/// A record that asks for a stop, found at start with its process still there (an earlier dashboard quit in the
/// middle of it, or died): this dashboard does not own it, and sends it nothing; it is followed until it ends.
#[test]
fn a_stop_found_at_start_sends_nothing() {
    let fake = Fake::new("resume-stop");
    let store = fake.store();
    let mut leader = Command::new("sleep").arg("30").process_group(0).spawn().unwrap();
    let pid = leader.id();
    let mut r = record("1-1-1", 1, JobKind::Round, pid);
    r.proc_start = Some(launcher::identify(pid).unwrap().unwrap().start);
    r.stop_requested = true;
    store.save(&r).unwrap();
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "restored", |a| !a.jobs.jobs.is_empty());
    l.idle(&mut app, Duration::from_millis(500));
    assert!(leader.try_wait().unwrap().is_none(), "the restored job's process was signalled");
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Running));
    leader.kill().unwrap();
    leader.wait().unwrap();
}

/// A GHE PR whose listing account gh does not store on that host: `-u` can't name it, and without `-u` the round
/// could post as whichever account gh uses when it runs (another one by then). No job starts: the dialog says why,
/// with only Close. Once gh stores the login, the job runs with `-u <login>`, as the account the dialog names.
#[test]
fn no_round_without_a_stored_login_for_the_prs_account() {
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
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let screen = l.screen();
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert_eq!(
        launch.check.as_ref().unwrap_err(),
        "no stored gh login for gm on ghe.example.com: the round could post as another account; \
         run gh auth login --hostname ghe.example.com"
    );
    assert_eq!(app.dialog.as_ref().unwrap().buttons().len(), 1, "only Close");
    assert!(screen.contains("no stored gh login for gm on ghe.example.com"), "the dialog does not say why");
    press(&mut app, "y");
    assert!(app.dialog.is_none());
    l.idle(&mut app, Duration::from_millis(500));
    assert!(app.jobs.jobs.is_empty() && fake.store().records().is_empty(), "a job started");
    assert!(fake.job_calls().is_empty() && fake.read("posted-as").is_empty());
    // gh stores the login now: the job runs with -u, as that account.
    std::fs::remove_file(fake.0.join("nologin.gm")).unwrap();
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    let screen = l.screen();
    let Some(Dialog::Launch(launch)) = &app.dialog else { unreachable!() };
    assert_eq!(&app.launch_argv(launch)[2..], [url, "-y", "-u", "gm", "--no-merge-notice"]);
    assert!(screen.contains("gm on ghe.example.com"), "the dialog does not name the account");
    press(&mut app, "\n");
    l.until(&mut app, "done", |a| job_state(a, "ghe.example.com/o/r#7") == Some(JobState::Done));
    assert_eq!(fake.read("posted-as"), "gm\n", "the job ran as another account than the dialog named");
    let record = &fake.store().records()[0];
    assert_eq!((record.account.as_deref(), record.login.as_deref()), (Some("gm"), Some("gm")));
}

/// Run by `quitting_finishes_a_stop_under_way` in a process of its own (the variable names the fake's folder): a
/// dashboard starts a job that ignores SIGTERM, stops it with `K`, and quits at once, as `main` does: it waits for the
/// stop (`shutdown_jobs`), then exits. Without the variable, it does nothing.
#[test]
fn quit_helper() {
    let Some(dir) = std::env::var_os("GH_PR_REVIEW_DASH_QUIT_HELPER") else { return };
    let fake = Fake::at(PathBuf::from(dir), false);
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    fake.wait_for("child.pid");
    l.until(&mut app, "running", running("github.com/o/r#1"));
    press(&mut app, "JK\n");
    l.until(&mut app, "stopping", |a| a.stopping() == 1);
    press(&mut app, "qy");
    assert!(app.should_quit);
    assert!(app.shutdown_jobs());
    std::mem::forget(fake);
    std::process::exit(0);
}

/// A quit while a stop is under way finishes it, SIGKILL included, before the dashboard's process exits (at most 5 s):
/// a job that ignores SIGTERM is not left running. The process boundary is real: the dashboard is a process of its own.
#[test]
fn quitting_finishes_a_stop_under_way() {
    let fake = Fake::new("quit-stop");
    fake.set("job.sleep", "30");
    fake.set("with-child", "");
    fake.set("ignore-term", "");
    let start = Instant::now();
    let out = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "quit_helper", "--test-threads=1", "--nocapture"])
        .env("GH_PR_REVIEW_DASH_QUIT_HELPER", &fake.0)
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stdout));
    let took = start.elapsed();
    let (job, child) = (fake.read("job.pid").trim().to_string(), fake.read("child.pid").trim().to_string());
    assert!(!job.is_empty() && !child.is_empty());
    // Gone when the dashboard exited: killed (they ignore SIGTERM), so only their reaping (by init) can be pending.
    assert!(gone(&job), "the job {job} outlived the quit");
    assert!(gone(&child), "its child {child} outlived the quit");
    assert!(took < Duration::from_secs(15), "took {took:?}");
}

/// Two dashboards on one jobs folder share `dash.max_jobs` and the one-job-per-PR rule: admission reads the records
/// under the folder's lock. With one job at most, the second dashboard's job waits for the first's; on the same PR,
/// the second refuses.
#[test]
fn two_dashboards_share_the_limit_and_the_pr_rule() {
    let fake = Fake::new("two");
    fake.set("job.sleep", "2");
    let config = || Config { max_jobs: 1, ..Config::default() };
    let (la, lb) = (Loop::new(&fake), Loop::new(&fake));
    let (mut a, mut b) = (fake.app(config(), &la), fake.app(config(), &lb));
    la.started(&mut a);
    lb.started(&mut b);
    // A runs a round on #1.
    press(&mut a, "r");
    la.until(&mut a, "checked", launch_dialog);
    press(&mut a, "\n");
    la.until(&mut a, "running", running("github.com/o/r#1"));
    // B, opened before: a preview of #2 waits, as one job runs.
    press(&mut b, "jp");
    lb.until(&mut b, "checked", launch_dialog);
    press(&mut b, "\n");
    lb.until(&mut b, "admitted", |b| !message(b).starts_with("Starting"));
    assert_eq!(job_state(&b, "github.com/o/r#2"), Some(JobState::Queued));
    assert_eq!(message(&b), "The preview of #2 is queued: 1 jobs run (dash.max_jobs)");
    // B on #1: refused, either immediately once live discovery sees A's job or at admission under the lock.
    press(&mut b, "kr");
    lb.until(&mut b, "checked or refused", |b| launch_dialog(b) || message(b).contains("already has a round running"));
    if launch_dialog(&b) {
        press(&mut b, "\n");
        lb.until(&mut b, "refused", |b| message(b).contains("already has a round running"));
    }
    assert!(message(&b).contains("r#1 already has a round running"), "{}", message(&b));
    // A's ends: B's starts, after it.
    lb.until(&mut b, "started", |b| job_state(b, "github.com/o/r#2") != Some(JobState::Queued));
    la.until(&mut a, "A's ended", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Done));
    lb.until(&mut b, "B's ended", |b| job_state(b, "github.com/o/r#2") == Some(JobState::Done));
    let store = fake.store();
    let records = store.records();
    let (ra, rb) = (
        records.iter().find(|r| r.kind == JobKind::Round).unwrap(),
        records.iter().find(|r| r.kind == JobKind::Preview).unwrap(),
    );
    assert!(store.exit(&ra.id).unwrap().1 <= rb.started_at, "B's job started while A's ran");
    assert_eq!(fake.job_calls().len(), 2);
}

/// `K` on a queued job asks first; confirmed, it takes the job off the queue. If the job started while the dialog was
/// open, confirming does not stop it: the dialog asks again, to stop it. The log of a job taken off the queue closes.
#[test]
fn taking_a_job_off_the_queue_asks_and_never_stops_one_that_started() {
    let fake = Fake::new("unqueue");
    fake.set("job.sleep", "2");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config { max_jobs: 1, ..Config::default() }, &l);
    l.started(&mut app);
    press(&mut app, "r");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "running", running("github.com/o/r#1"));
    press(&mut app, "jp");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "queued", |a| job_state(a, "github.com/o/r#2") == Some(JobState::Queued));
    // In the Jobs view, the queued job is the second row.
    press(&mut app, "JjK");
    assert!(matches!(&app.dialog, Some(Dialog::StopJob { queued: true, .. })));
    press(&mut app, "\x1b");
    l.idle(&mut app, Duration::from_millis(200));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Queued), "Esc took it off");
    // Asked again, and left open until the job starts.
    press(&mut app, "K");
    assert!(matches!(&app.dialog, Some(Dialog::StopJob { queued: true, .. })));
    l.until(&mut app, "started", running("github.com/o/r#2"));
    press(&mut app, "\n");
    l.idle(&mut app, Duration::from_millis(300));
    assert!(
        matches!(&app.dialog, Some(Dialog::StopJob { queued: false, note: Some(_), selected: 1, .. })),
        "{:?}",
        app.dialog
    );
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Running), "confirming the removal stopped it");
    press(&mut app, "\x1b");
    l.until(&mut app, "ended", |a| a.jobs.running() == 0);
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Done));

    // A queued job's log, then K: confirmed, the log closes with a message.
    fake.set("job.sleep", "3");
    press(&mut app, "\x1b");
    l.until(&mut app, "dashboard", |a| a.view == View::Dashboard);
    press(&mut app, "kr");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "running", running("github.com/o/r#1"));
    press(&mut app, "jp");
    l.until(&mut app, "checked", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "queued", |a| job_state(a, "github.com/o/r#2") == Some(JobState::Queued));
    press(&mut app, "Jggj\n");
    assert_eq!(app.view, View::Log);
    let id = app.log.as_ref().unwrap().id.clone();
    assert_eq!(app.jobs.get(&id).unwrap().state, JobState::Queued);
    press(&mut app, "K\n");
    l.until(&mut app, "the log closed", |a| message(a).starts_with("Took"));
    assert_eq!(app.view, View::Jobs);
    assert!(app.log.is_none() && app.jobs.get(&id).is_none());
    assert_eq!(message(&app), "Took the job of #2 off the queue: its log closed");
}

/// Four jobs that ended while no dashboard ran: their toasts show three at a time, the fourth when one goes; each
/// record is marked shown when its toast is on screen, not before.
#[test]
fn restored_ends_show_every_toast_in_turn() {
    let fake = Fake::new("toasts");
    let store = fake.store();
    for (i, code) in [(1, "0"), (2, "1"), (3, "5"), (4, "1")] {
        let id = format!("1-1-{i}");
        store.save(&record(&id, i, JobKind::Preview, dead_pid())).unwrap();
        std::fs::write(store.file(&id, "exit"), format!("{code}\n")).unwrap();
    }
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "three toasts", |a| a.toasts.len() == 3);
    assert_eq!(app.toast_queue.len(), 1);
    let notified = || store.records().iter().filter(|r| r.notified).map(|r| r.id.clone()).collect::<Vec<_>>();
    wait("three marked", || notified().len() == 3);
    l.idle(&mut app, Duration::from_millis(300));
    assert_eq!(notified(), ["1-1-1", "1-1-2", "1-1-3"], "the fourth is marked before it shows");
    // The first three go; the fourth shows, and is marked.
    app.tick(Instant::now() + Duration::from_secs(9));
    assert_eq!(toasts(&app), ["Preview of #4 failed · see the log"]);
    wait("four marked", || notified().len() == 4);
}

/// `c` in a folder where files can't be deleted: the jobs stay, listed and on disk, and the message names them.
#[test]
fn clearing_says_which_jobs_could_not_be_cleared() {
    if Command::new("id").arg("-u").output().is_ok_and(|o| o.stdout.starts_with(b"0\n")) {
        eprintln!("skipped: root deletes files in a read-only folder");
        return;
    }
    let fake = Fake::new("clear");
    let store = fake.store();
    store.save(&record("1-1-1", 2, JobKind::Preview, dead_pid())).unwrap();
    std::fs::write(store.file("1-1-1", "exit"), "0\n").unwrap();
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "done", |a| job_state(a, "github.com/o/r#2") == Some(JobState::Done));
    std::fs::set_permissions(store.dir(), std::fs::Permissions::from_mode(0o500)).unwrap();
    press(&mut app, "Jc");
    l.until(&mut app, "answered", |a| message(a).starts_with("Cleared"));
    std::fs::set_permissions(store.dir(), std::fs::Permissions::from_mode(0o700)).unwrap();
    let text = message(&app);
    assert!(text.starts_with("Cleared 0 finished jobs; could not clear the preview of #2 ("), "{text}");
    assert!(app.message.as_ref().unwrap().error);
    assert_eq!(app.jobs.jobs.len(), 1);
    assert_eq!(store.records().len(), 1);
    assert!(store.file("1-1-1", "exit").exists());
    press(&mut app, "c");
    l.until(&mut app, "cleared", |a| message(a) == "Cleared 1 finished job");
    assert!(app.jobs.jobs.is_empty() && store.records().is_empty());
}

/// `dash.watch_notifications`, through the CLI: the first poll goes with the first refresh, without ETags; the next one
/// gives the ETags it answered, and an answer that says changed reads the status again.
#[test]
fn a_poll_that_says_changed_reads_the_status_again() {
    let fake = Fake::new("poll");
    let answer = |changed: bool, etag: &str| {
        format!(
            r#"{{"schema":1,"changed":{changed},"interval":60,"etags":{{"github.com me":"\"{etag}\""}},
            "accounts":[{{"host":"github.com","user":"me","ok":true,"changed":{changed},"error":null}}]}}"#
        )
    };
    fake.set("poll.json", &answer(false, "e0"));
    let l = Loop::new(&fake);
    let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
    app.now = unix_now();
    app.cli = Some(fake.argv());
    app.start();
    l.started(&mut app);
    l.until(&mut app, "the first poll answered", |a| a.poll.in_flight.is_none() && a.poll.next.is_some());
    assert_eq!(fake.read("polls"), "poll --since {}\n");
    assert!(!fake.read("calls").contains("poll"), "polls are not in calls");
    let refreshes = || fake.read("calls").lines().filter(|l| *l == "status --json").count();
    assert_eq!(refreshes(), 1);

    fake.set("poll.json", &answer(true, "e1"));
    app.poll.next = Some(Instant::now());
    l.until(&mut app, "a refresh after the change", |a| !a.refreshing && refreshes() == 2);
    assert_eq!(fake.read("polls").lines().nth(1), Some(r#"poll --since {"github.com me":"\"e0\""}"#));
    assert_eq!(app.poll.etags["github.com me"], "\"e1\"");
    assert!(app.poll.follow_up.is_some(), "and one more a minute later");
}

/// An external CLI run written to `<state>/jobs/` while the dashboard is open is discovered live, matches PRs
/// case-insensitively, counts toward `dash.max_jobs` and one-job-per-PR, refuses `K` without suggesting a group kill,
/// does not block quitting on its own, and triggers a refresh and toast when it ends.
#[test]
fn external_cli_run_is_discovered_live_counted_and_refreshes_on_end() {
    let fake = Fake::new("ext-live");
    fake.set("job.sleep", "1");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config { max_jobs: 1, ..Config::default() }, &l);
    l.started(&mut app);

    // Spawn a real non-setsid child process (`pgid != pid`) simulating an external CLI run.
    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let proc_id = gh_pr_review_dash::launcher::identify(pid).unwrap().expect("running child");
    let store = fake.store();
    let mut rec = record("1764140000-42-1", 1, JobKind::Round, pid);
    rec.pr = "github.com/O/R#1".into(); // mixed case to verify case-insensitive matching
    rec.started_at = unix_now();
    rec.pgid = proc_id.pgid;
    rec.proc_start = Some(proc_id.start);
    rec.external = true;
    std::fs::write(store.file(&rec.id, "log"), "Running code review...\n").unwrap();
    store.save(&rec).unwrap();

    // Discovered live while open.
    l.until(&mut app, "external job discovered", |a| a.jobs.active_for("github.com/o/r#1").is_some());
    assert_eq!(app.jobs.running(), 1);
    assert_eq!(app.jobs.active_for("github.com/o/r#1").unwrap().last_line.as_deref(), Some("Running code review..."));

    // One-job-per-PR refuses starting a round on #1.
    press(&mut app, "r");
    assert!(app.dialog.is_none());
    assert_eq!(message(&app), "r#1 already has a round running");

    // Counts toward `max_jobs`: starting a preview on #2 queues instead of launching.
    press(&mut app, "jp");
    l.until(&mut app, "checked #2", launch_dialog);
    press(&mut app, "\n");
    l.until(&mut app, "queued #2", |a| message(a).contains("queued"));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Queued));

    // `K` on the external job refuses and tells the user to stop it from its terminal (never suggesting a `kill`).
    press(&mut app, "JK\n");
    l.until(&mut app, "stop refused", |a| message(a).contains("outside the dashboard"));
    assert_eq!(
        message(&app),
        format!("This job was started outside the dashboard (PID {pid}); stop it from the terminal that started it")
    );

    // Finish the external run (simulating its posted round landing on GitHub) and write `.exit`:
    // refreshes status, toasts with the new round numbers, and starts queued #2.
    let now_iso =
        String::from_utf8(Command::new("date").args(["-u", "+%Y-%m-%dT%H:%M:%SZ"]).output().unwrap().stdout).unwrap();
    fake.set("status.json", &fake.read("status-after.json").replace("@NOW@", now_iso.trim()));
    let _ = child.kill();
    let _ = child.wait();
    std::fs::write(store.file(&rec.id, "exit"), "0\n").unwrap();
    l.until(&mut app, "external round toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app)[0], "Round 3 posted · #1 · blocking 2 (was 4) · converging");
    l.until(&mut app, "queued #2 finished", |a| job_state(a, "github.com/o/r#2") == Some(JobState::Done));
    assert!(app.shutdown_jobs());
}

/// External CLI runs that finished while the dashboard was closed appear quietly in Jobs without startup toasts, and
/// a running external job alone does not block `q`.
#[test]
fn external_finished_runs_list_quietly_on_startup_and_external_only_does_not_block_quit() {
    let fake = Fake::new("ext-quiet");
    let store = fake.store();
    let mut done = record("1764140000-10-1", 1, JobKind::Round, dead_pid());
    done.external = true;
    store.save(&done).unwrap();
    std::fs::write(store.file(&done.id, "exit"), "0\n").unwrap();

    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let proc_id = gh_pr_review_dash::launcher::identify(pid).unwrap().expect("running child");
    let mut live = record("1764140000-10-2", 2, JobKind::Preview, pid);
    live.external = true;
    live.pgid = proc_id.pgid;
    live.proc_start = Some(proc_id.start);
    store.save(&live).unwrap();

    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);
    l.until(&mut app, "both external jobs listed", |a| a.jobs.jobs.len() == 2);
    l.idle(&mut app, Duration::from_millis(400));
    assert!(app.toasts.is_empty(), "finished external job should not toast on startup: {:?}", toasts(&app));
    assert_eq!(job_state(&app, "github.com/o/r#1"), Some(JobState::Done));
    assert_eq!(job_state(&app, "github.com/o/r#2"), Some(JobState::Running));
    wait("marked notified quietly", || store.record(&done.id).unwrap().notified);

    // Only an external job is running: `q` quits immediately without the Quit dialog.
    press(&mut app, "q");
    assert!(app.dialog.is_none());
    assert!(app.should_quit);
    let _ = child.kill();
    let _ = child.wait();
    assert!(app.shutdown_jobs());
}

/// An external `--no-post` run updates its record with `has_preview: true` before writing `.exit`; the dashboard picks
/// up `has_preview` on exit and lets the user read and post the saved review with `P`.
#[test]
fn external_preview_can_be_read_and_posted_from_jobs() {
    let fake = Fake::new("ext-preview");
    let revision = "a".repeat(64);
    fake.set(
        "saved-preview.json",
        &serde_json::json!({
            "account": "me", "decision": "comment", "head": "1".repeat(40), "revision": revision,
            "body": "### External preview\nLooks good.",
        })
        .to_string(),
    );
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);

    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let proc_id = gh_pr_review_dash::launcher::identify(pid).unwrap().expect("running child");
    let store = fake.store();
    let mut rec = record("1764140000-55-1", 1, JobKind::Preview, pid);
    rec.started_at = unix_now();
    rec.pgid = proc_id.pgid;
    rec.proc_start = Some(proc_id.start);
    rec.external = true;
    rec.argv = vec!["gh".into(), "pr-review".into(), URL1.into(), "--no-post".into()];
    store.save(&rec).unwrap();

    l.until(&mut app, "external preview running", running("github.com/o/r#1"));

    // CLI saves preview.json, sets has_preview: true, then writes `.exit`.
    rec.has_preview = true;
    store.save(&rec).unwrap();
    let _ = child.kill();
    let _ = child.wait();
    std::fs::write(store.file(&rec.id, "exit"), "0\n").unwrap();

    l.until(&mut app, "external preview done with saved preview", |a| {
        a.jobs.get(&rec.id).is_some_and(gh_pr_review_dash::jobs::Job::has_saved_preview)
    });
    press(&mut app, "JP");
    l.until(&mut app, "preview dialog open", |a| matches!(a.dialog, Some(Dialog::PostPreview { .. })));
    assert!(l.screen().contains("External preview"));
    // Scroll/draw so seen_all is true, then confirm Post review.
    l.draw(&mut app);
    press(&mut app, "\t\n");
    l.until(&mut app, "published", |a| {
        a.jobs.jobs.iter().any(|j| j.record.kind == JobKind::Publish && j.state == JobState::Done)
    });
    assert_eq!(fake.job_calls(), [format!("preview {URL1} {} --post --revision {revision} -u me -y", rec.id)]);
    assert!(app.shutdown_jobs());
}

/// An external run aborted at the interactive post prompt sets `stop_requested: true` before writing exit 130; the
/// dashboard reads it as `Stopped`, not `Done` / `"Round posted"`.
#[test]
fn external_aborted_run_reads_as_stopped() {
    let fake = Fake::new("ext-abort");
    let l = Loop::new(&fake);
    let mut app = fake.app(Config::default(), &l);
    l.started(&mut app);

    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let proc_id = gh_pr_review_dash::launcher::identify(pid).unwrap().expect("running child");
    let store = fake.store();
    let mut rec = record("1764140000-77-1", 1, JobKind::Round, pid);
    rec.started_at = unix_now();
    rec.pgid = proc_id.pgid;
    rec.proc_start = Some(proc_id.start);
    rec.external = true;
    store.save(&rec).unwrap();

    l.until(&mut app, "external round running", running("github.com/o/r#1"));

    rec.stop_requested = true;
    store.save(&rec).unwrap();
    let _ = child.kill();
    let _ = child.wait();
    std::fs::write(store.file(&rec.id, "exit"), "130\n").unwrap();

    l.until(&mut app, "stopped", |a| job_state(a, "github.com/o/r#1") == Some(JobState::Stopped));
    l.until(&mut app, "toasted", |a| !a.toasts.is_empty());
    assert_eq!(toasts(&app), ["Stopped the round of #1"]);
    assert!(app.shutdown_jobs());
}

/// Two open dashboards observing the same external job: even when `notified: true` is already persisted on disk by
/// another dashboard before this dashboard's worker sees `.exit` (both for a job observed running and for a fast job
/// discovered already finished), this dashboard still refreshes status, invalidates PR detail, and toasts.
#[test]
fn two_dashboards_both_refresh_and_toast_when_external_job_finishes() {
    use gh_pr_review_dash::app::{Freshness, ShowState};

    let fake_a = Fake::new("ext-two-dash-a");
    let fake_b = Fake::new("ext-two-dash-b");
    let jobs_dir = fake_a.jobs_dir();
    let (la, lb) = (Loop::new(&fake_a), Loop::new(&fake_b));
    let mut a = fake_a.app_in_jobs_dir(Config::default(), &la, jobs_dir.clone());
    let mut b = fake_b.app_in_jobs_dir(Config::default(), &lb, jobs_dir);
    la.started(&mut a);
    lb.started(&mut b);
    // Load PR #1's detail in B; fake_b has its own CLI call log, isolated from dashboard A.
    let b_show_calls =
        || fake_b.read("calls").lines().filter(|l| l.starts_with("show ") && l.contains("/pull/1")).count();
    lb.until(&mut b, "B loaded initial detail", |b| {
        matches!(b.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh)))
    });
    let b_shows_before = b_show_calls();

    // Case 1: both dashboards observe the external round running. Persist `notified: true` before exposing `.exit`
    // so B's worker is guaranteed to read `fresh.notified == true` from disk when processing the completion.
    let mut child = Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id();
    let proc_id = gh_pr_review_dash::launcher::identify(pid).unwrap().expect("running child");
    let store = fake_a.store();
    let mut rec = record("1764140000-88-1", 1, JobKind::Round, pid);
    rec.started_at = unix_now();
    rec.pgid = proc_id.pgid;
    rec.proc_start = Some(proc_id.start);
    rec.external = true;
    store.save(&rec).unwrap();

    la.until(&mut a, "A sees external job", running("github.com/o/r#1"));
    lb.until(&mut b, "B sees external job", running("github.com/o/r#1"));

    let now_iso =
        String::from_utf8(Command::new("date").args(["-u", "+%Y-%m-%dT%H:%M:%SZ"]).output().unwrap().stdout).unwrap();
    let after = fake_a.read("status-after.json").replace("@NOW@", now_iso.trim());
    fake_a.set("status.json", &after);
    fake_b.set("status.json", &after);
    // Deterministic ordering: another dashboard's `notified: true` is on disk before `.exit` is visible to B.
    rec.notified = true;
    store.save(&rec).unwrap();
    let _ = child.kill();
    let _ = child.wait();
    std::fs::write(store.file(&rec.id, "exit"), "0\n").unwrap();

    la.until(&mut a, "A toasted", |a| !a.toasts.is_empty());

    // Deliver B's completion event without running its new effects yet: verify B invalidates its cached detail
    // directly from `job_ended`, before any status refresh answers.
    let until = Instant::now() + Duration::from_secs(15);
    let mut saw_ended = false;
    while !saw_ended {
        assert!(Instant::now() < until, "B did not receive JobsMsg::Ended in 15 s");
        if let Ok(Event::Worker(msg)) = lb.rx.recv_timeout(Duration::from_millis(20)) {
            if matches!(
                msg,
                gh_pr_review_dash::app::WorkerMsg::Jobs(gh_pr_review_dash::jobs_worker::JobsMsg::Ended(ref ids))
                    if ids.iter().any(|id| id == &rec.id)
            ) {
                saw_ended = true;
            }
            b.on_worker(msg);
        }
    }
    assert!(
        matches!(b.selected_show(), Some(ShowState::Loaded(_, Freshness::Updating))),
        "expected B to invalidate its detail immediately on completion, got {:?}",
        b.selected_show()
    );

    lb.until(&mut b, "B toasted and refreshed its own detail", |b| {
        !b.toasts.is_empty() && b_show_calls() > b_shows_before
    });
    assert_eq!(toasts(&b), ["Round 3 posted · #1 · blocking 2 (was 4) · converging"]);

    // Case 2: a fast external preview already marked `notified: true` by A before B's sync_folder discovers it.
    let mut fast = record("1764140000-88-2", 2, JobKind::Preview, dead_pid());
    fast.started_at = unix_now();
    fast.external = true;
    fast.has_preview = true;
    fast.notified = true; // as if A already acknowledged it before B's 1s scan ran
    store.save(&fast).unwrap();
    std::fs::write(store.file(&fast.id, "exit"), "0\n").unwrap();

    lb.until(&mut b, "B discovers fast external job and toasts", |b| b.toasts.len() >= 2);
    assert_eq!(toasts(&b)[1], "Preview of #2 done · open Jobs to read or post");
    assert!(a.shutdown_jobs());
    assert!(b.shutdown_jobs());
}
