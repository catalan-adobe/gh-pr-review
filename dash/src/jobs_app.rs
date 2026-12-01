//! The app's side of jobs: `r` and `p` (the loop check, then a confirm dialog), the queue, the Jobs view and the log,
//! `K`, `c`, quitting with jobs running, and what a job's end does (a toast, a refresh).
//!
//! The tick reads the jobs' files (`poll_jobs`): an `.exit` file ends a job; a job whose process is gone without one
//! is lost. A job's end refreshes the status, so the PR's list row and its detail are read again; a posted round's
//! toast waits for a status started after the round ended, as its numbers come from there.

use crate::app::{App, CheckRequest, Effect, View};
use crate::cli::pr_url;
use crate::config::Notify;
use crate::jobs::{self, CheckAnswer, Job, JobKind, JobRecord, JobState, Toast};
use crate::keys::Action;
use crate::launcher::{self, Store};
use crate::model::PrRef;
use crossterm::event::{KeyCode, KeyEvent};
use std::collections::HashMap;
use std::process::Child;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// How long a toast stays.
const TOAST: Duration = Duration::from_secs(8);
/// The most toasts on screen at once.
const MAX_TOASTS: usize = 3;
/// How much of a log the log view reads: its end.
const LOG_BYTES: u64 = 512 * 1024;

pub fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

/// What jobs need: where their files go, the CLI they run, and the processes this dashboard started (reaped on the
/// tick, so that an ended one is seen gone).
pub struct JobsCtx {
    pub store: Store,
    pub cli: Vec<String>,
    children: HashMap<String, Child>,
    next_seq: u64,
}

/// A toast on screen until `until`.
#[derive(Debug, Clone)]
pub struct ToastMsg {
    pub toast: Toast,
    pub until: Instant,
}

/// A job's log, full screen.
#[derive(Debug, Clone, Default)]
pub struct LogView {
    pub id: String,
    pub lines: Vec<String>,
    /// The log's size when it was read: it is read again when that changes.
    pub size: u64,
    pub scroll: usize,
    /// At the end, and kept there as lines come.
    pub follow: bool,
    /// Written by the renderer.
    pub view_height: usize,
}

impl LogView {
    pub fn max_scroll(&self) -> usize {
        self.lines.len().saturating_sub(self.view_height.max(1))
    }
}

/// A dialog's buttons do one of these.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Choice {
    /// Start the job; `force`: with `--force-round`.
    Start {
        force: bool,
    },
    Stop,
    Quit,
    Cancel,
}

#[derive(Debug, Clone)]
pub enum Dialog {
    /// The loop check runs; `id` tells its answer from an earlier dialog's.
    Checking {
        id: u64,
        kind: JobKind,
        key: String,
    },
    /// The check's answer and the job it would start.
    Launch(Box<Launch>),
    StopJob {
        id: String,
        selected: usize,
    },
    Quit {
        selected: usize,
    },
}

#[derive(Debug, Clone)]
pub struct Launch {
    pub kind: JobKind,
    pub key: String,
    pub url: String,
    pub check: Result<CheckAnswer, String>,
    pub selected: usize,
}

impl Launch {
    /// Whether the job needs `--force-round`: the check stopped it (3) or found nothing new (5).
    pub fn forced(&self) -> bool {
        matches!(&self.check, Ok(a) if a.code == 3 || a.code == 5)
    }
}

impl Dialog {
    /// The buttons, as (label, choice).
    pub fn buttons(&self) -> Vec<(&'static str, Choice)> {
        match self {
            Dialog::Checking { .. } => vec![("Cancel", Choice::Cancel)],
            Dialog::Launch(l) => match &l.check {
                Err(_) => vec![("Close", Choice::Cancel)],
                Ok(_) if l.forced() => vec![("Run anyway", Choice::Start { force: true }), ("Cancel", Choice::Cancel)],
                Ok(_) => vec![("Start", Choice::Start { force: false }), ("Cancel", Choice::Cancel)],
            },
            Dialog::StopJob { .. } => vec![("Stop", Choice::Stop), ("Cancel", Choice::Cancel)],
            Dialog::Quit { .. } => vec![("Quit", Choice::Quit), ("Cancel", Choice::Cancel)],
        }
    }

    pub fn selected(&self) -> usize {
        match self {
            Dialog::Checking { .. } => 0,
            Dialog::Launch(l) => l.selected,
            Dialog::StopJob { selected, .. } | Dialog::Quit { selected } => *selected,
        }
    }

    fn select(&mut self, i: usize) {
        match self {
            Dialog::Checking { .. } => {}
            Dialog::Launch(l) => l.selected = i,
            Dialog::StopJob { selected, .. } | Dialog::Quit { selected } => *selected = i,
        }
    }
}

/// The command a job runs: the CLI, the PR, `-y` (a loop-check stop then exits 3 instead of asking), the account,
/// the model when `dash.model` sets one, `--no-post` for a preview, `--force-round` when asked.
pub fn job_argv(
    cli: &[String],
    url: &str,
    account: Option<&str>,
    model: Option<&str>,
    kind: JobKind,
    force: bool,
) -> Vec<String> {
    let mut argv: Vec<String> = cli.to_vec();
    argv.extend([url.to_string(), "-y".into()]);
    if let Some(login) = account {
        argv.extend(["-u".into(), login.to_string()]);
    }
    if let Some(model) = model {
        argv.extend(["--model".into(), model.to_string()]);
    }
    if kind == JobKind::Preview {
        argv.push("--no-post".into());
    }
    if force {
        argv.push("--force-round".into());
    }
    argv
}

/// A command line as a shell would read it back: arguments with spaces or quotes in single quotes.
pub fn shell_line(argv: &[String]) -> String {
    let safe = |a: &str| !a.is_empty() && a.chars().all(|c| c.is_ascii_alphanumeric() || "-_./:=@#%+,".contains(c));
    argv.iter()
        .map(|a| if safe(a) { a.clone() } else { format!("'{}'", a.replace('\'', r"'\''")) })
        .collect::<Vec<_>>()
        .join(" ")
}

/// `#823`: how toasts and messages name a PR.
fn number(key: &str) -> String {
    format!("#{}", PrRef::parse(key).number)
}

impl App {
    /// Turns jobs on: `store` is the jobs folder, `cli` the CLI's argv. The jobs found in the folder are tracked: the
    /// tick tells the running ones from the ended ones, whose end shows once. Call it after `start`, so that the first
    /// refresh counts for the jobs that ended while no dashboard ran.
    pub fn enable_jobs(&mut self, store: Store, cli: Vec<String>) {
        for record in store.records() {
            if self.jobs.get(&record.id).is_none() {
                // Running until the files say otherwise.
                self.jobs.jobs.push(Job { record, state: JobState::Running, ended_at: None, last_line: None });
            }
        }
        self.jobs_ctx = Some(JobsCtx { store, cli, children: HashMap::new(), next_seq: 1 });
        self.poll_jobs();
    }

    pub fn jobs_enabled(&self) -> bool {
        self.jobs_ctx.is_some()
    }

    // ── the files ───────────────────────────────────────────────────────────

    /// Reads the running jobs' files: ends, last log lines; then starts queued jobs, and reads the open log again.
    pub(crate) fn poll_jobs(&mut self) {
        let Some(ctx) = self.jobs_ctx.as_mut() else { return };
        // Reap the jobs started here that ended: their PID is gone then.
        ctx.children.retain(|_, child| !matches!(child.try_wait(), Ok(Some(_)) | Err(_)));
        let mut ended = Vec::new();
        for job in self.jobs.jobs.iter_mut().filter(|j| j.state == JobState::Running) {
            let r = &job.record;
            let alive = ctx.children.contains_key(&r.id) || launcher::alive(r);
            // The exit file is read after the liveness check too: the wrapper writes it just before it exits.
            let exit = ctx.store.exit(&r.id).or_else(|| if alive { None } else { ctx.store.exit(&r.id) });
            let state = JobState::from_files(exit.as_ref().map(|(t, _)| t.as_str()), alive, r.stop_requested);
            if state == JobState::Running {
                job.last_line = ctx.store.last_line(&r.id);
            } else {
                job.state = state;
                job.ended_at = Some(exit.map_or_else(unix_now, |(_, at)| at));
                ended.push(r.id.clone());
            }
        }
        for id in ended {
            self.job_ended(&id);
        }
        self.start_queued();
        self.read_log();
    }

    /// Starts queued jobs while fewer than `dash.max_jobs` run.
    fn start_queued(&mut self) {
        let max = self.config.max_jobs;
        while let Some(id) = self.jobs.next_to_start(max).map(|j| j.id().to_string()) {
            let Some(ctx) = self.jobs_ctx.as_mut() else { return };
            let Some(job) = self.jobs.get_mut(&id) else { return };
            match launcher::launch(&ctx.store, &mut job.record, unix_now()) {
                Ok(child) => {
                    job.state = JobState::Running;
                    ctx.children.insert(id, child);
                }
                Err(e) => {
                    job.state = JobState::Failed(None);
                    job.ended_at = Some(unix_now());
                    job.record.notified = true;
                    let what = format!("the {} of {}", job.record.kind.name(), number(&job.record.pr));
                    self.warn(format!("Could not start {what}: {e}"));
                }
            }
        }
    }

    /// A job ended: refresh the status, and show its end once, a posted round's after that refresh.
    fn job_ended(&mut self, id: &str) {
        let Some(job) = self.jobs.get(id).cloned() else { return };
        if job.record.notified {
            return;
        }
        let epoch = self.refresh_after(job.ended_at.unwrap_or_else(unix_now));
        if jobs::toast_needs_refresh(&job) {
            self.awaiting.push((id.to_string(), epoch));
        } else {
            self.show_job_toast(id, true);
        }
    }

    /// The refresh epoch whose status is read after `ended_at`: the one running when it started after, else the next
    /// (started now, or after the one running).
    fn refresh_after(&mut self, ended_at: i64) -> u64 {
        let covers = ended_at < self.refresh_started_at;
        if self.refreshing {
            if covers {
                return self.refresh_epoch;
            }
            self.refresh_again = true;
            return self.refresh_epoch + 1;
        }
        if covers && self.refresh_done == self.refresh_epoch && self.status.is_some() {
            return self.refresh_done;
        }
        self.start_refresh();
        self.refresh_epoch
    }

    /// A `status --json` answered: the toasts that waited for it show, and a refresh asked for meanwhile starts.
    pub(crate) fn status_answered(&mut self, ok: bool) {
        let done = self.refresh_done;
        let (ready, waiting): (Vec<_>, Vec<_>) = self.awaiting.drain(..).partition(|(_, e)| *e <= done);
        self.awaiting = waiting;
        for (id, _) in ready {
            // A failed refresh has no numbers to give: the toast goes without them.
            self.show_job_toast(&id, ok);
        }
        if self.refresh_again && !self.refreshing {
            self.refresh_again = false;
            self.start_refresh();
        }
    }

    /// Shows a job's end and marks it shown in its record, so a later start does not show it again.
    fn show_job_toast(&mut self, id: &str, with_status: bool) {
        let Some(job) = self.jobs.get(id).cloned() else { return };
        let pr = self.status.as_ref().and_then(|s| s.find(&job.record.pr)).filter(|_| with_status);
        self.push_toast(jobs::toast(&job, pr));
        if let Some(job) = self.jobs.get_mut(id) {
            job.record.notified = true;
            if let Some(ctx) = &self.jobs_ctx
                && let Err(e) = ctx.store.save(&job.record)
            {
                let e = format!("Could not save {}: {e}", ctx.store.file(id, "json").display());
                self.warn(e);
            }
        }
    }

    pub fn push_toast(&mut self, toast: Toast) {
        match self.config.notify {
            Notify::Toast => {}
            Notify::Bell => self.alerts.push("\x07".into()),
            Notify::Desktop => {
                let text: String = toast.text.chars().filter(|c| !c.is_control()).collect();
                self.alerts.push(format!("\x1b]9;gh pr-review: {text}\x07"));
            }
        }
        self.toasts.push(ToastMsg { toast, until: Instant::now() + TOAST });
        let extra = self.toasts.len().saturating_sub(MAX_TOASTS);
        self.toasts.drain(..extra);
    }

    // ── r and p ─────────────────────────────────────────────────────────────

    /// `r` and `p`: the loop check first, in the dialog.
    pub(crate) fn start_job_dialog(&mut self, kind: JobKind) {
        if !self.jobs_enabled() {
            self.warn("Jobs need the CLI: not with --fixtures, nor without a state folder");
            return;
        }
        let Some(pr) = self.selected_pr() else { return };
        let (key, url, account) = (pr.key.clone(), pr.url.clone(), pr.account.clone());
        if let Some(j) = self.jobs.active_for(&key) {
            let text = format!("{} already has a {} {}", pr.pr_ref().short(), j.record.kind.name(), j.state.title());
            self.warn(text);
            return;
        }
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.dialog = Some(Dialog::Checking { id, kind, key: key.clone() });
        self.effects.push(Effect::Check(CheckRequest { id, key, url, account }));
    }

    pub(crate) fn check_answered(&mut self, id: u64, check: Result<CheckAnswer, String>) {
        let Some(Dialog::Checking { id: current, kind, key }) = &self.dialog else { return };
        if *current != id {
            return;
        }
        let (kind, key) = (*kind, key.clone());
        let url = self.status.as_ref().and_then(|s| s.find(&key)).map(|p| p.url.clone()).unwrap_or_default();
        let url = if url.is_empty() { pr_url(&key) } else { url };
        let mut launch = Launch { kind, key, url, check, selected: 0 };
        // Past a stop or on the same commit, Cancel is the default.
        if launch.forced() {
            launch.selected = 1;
        }
        self.dialog = Some(Dialog::Launch(Box::new(launch)));
    }

    /// The command the dialog's job would run.
    pub fn launch_argv(&self, launch: &Launch) -> Vec<String> {
        let cli = self.jobs_ctx.as_ref().map(|c| c.cli.clone()).unwrap_or_default();
        let account = launch.check.as_ref().ok().and_then(|a| a.account.as_deref());
        job_argv(&cli, &launch.url, account, self.config.model.as_deref(), launch.kind, launch.forced())
    }

    fn launch(&mut self, launch: Launch) {
        let argv = self.launch_argv(&launch);
        let Some(ctx) = self.jobs_ctx.as_mut() else { return };
        let id = format!("{}-{}-{}", unix_now(), std::process::id(), ctx.next_seq);
        ctx.next_seq += 1;
        let record = JobRecord {
            id,
            kind: launch.kind,
            pr: launch.key.clone(),
            url: launch.url.clone(),
            account: launch.check.as_ref().ok().and_then(|a| a.account.clone()),
            login: launch.check.as_ref().ok().map(|a| a.login.clone()),
            argv,
            started_at: unix_now(),
            pid: 0,
            pgid: 0,
            stop_requested: false,
            notified: false,
        };
        if let Err(e) = self.jobs.enqueue(record) {
            self.warn(e);
            return;
        }
        self.start_queued();
        let what = format!("The {} of {}", launch.kind.name(), number(&launch.key));
        match self.jobs.active_for(&launch.key).map(|j| j.state) {
            Some(JobState::Running) => self.info(format!("{what} runs · J shows the jobs")),
            Some(JobState::Queued) => {
                self.info(format!("{what} is queued: {} jobs run (dash.max_jobs)", self.jobs.running()))
            }
            _ => {}
        }
    }

    // ── dialogs ─────────────────────────────────────────────────────────────

    pub(crate) fn dialog_key(&mut self, ev: KeyEvent) {
        let Some(dialog) = self.dialog.as_mut() else { return };
        let buttons = dialog.buttons();
        let n = buttons.len();
        let chosen = match ev.code {
            KeyCode::Esc | KeyCode::Char('n') => Some(Choice::Cancel),
            KeyCode::Enter => Some(buttons[dialog.selected().min(n - 1)].1),
            // `y`: the dialog's action, whichever button is selected.
            KeyCode::Char('y') => Some(buttons[0].1),
            KeyCode::Tab | KeyCode::Right | KeyCode::Char('l') => {
                dialog.select((dialog.selected() + 1) % n);
                None
            }
            KeyCode::BackTab | KeyCode::Left | KeyCode::Char('h') => {
                dialog.select((dialog.selected() + n - 1) % n);
                None
            }
            _ => None,
        };
        let Some(choice) = chosen else { return };
        let Some(dialog) = self.dialog.take() else { return };
        match (choice, dialog) {
            (Choice::Start { .. }, Dialog::Launch(l)) => self.launch(*l),
            (Choice::Stop, Dialog::StopJob { id, .. }) => self.stop_job(&id),
            (Choice::Quit, Dialog::Quit { .. }) => self.should_quit = true,
            _ => {}
        }
    }

    /// `q`: with jobs running or queued, ask first; running ones keep running.
    pub(crate) fn quit(&mut self) {
        if self.jobs.running() + self.jobs.queued() > 0 {
            self.dialog = Some(Dialog::Quit { selected: 0 });
        } else {
            self.should_quit = true;
        }
    }

    // ── the Jobs view and the log ───────────────────────────────────────────

    pub(crate) fn open_jobs_view(&mut self) {
        self.view = View::Jobs;
        self.log = None;
        self.pending.clear();
    }

    /// The job on the selected row of the Jobs view.
    pub fn selected_job(&self) -> Option<&Job> {
        let order = self.jobs.view_order();
        let i = *order.get(self.jobs_selected.min(order.len().saturating_sub(1)))?;
        self.jobs.jobs.get(i)
    }

    /// The keys of the Jobs view and the log. False for the actions that work everywhere (help, palette, refresh,
    /// quit); the PR's actions do nothing here.
    pub(crate) fn dispatch_jobs_view(&mut self, action: Action) -> bool {
        use Action::*;
        if matches!(action, Help | Palette | Refresh | Quit) {
            return false;
        }
        if self.view == View::Log {
            let page = self.log.as_ref().map_or(10, |l| (l.view_height / 2).max(1)) as isize;
            match action {
                MoveDown => self.scroll_log(1),
                MoveUp => self.scroll_log(-1),
                HalfPageDown => self.scroll_log(page),
                HalfPageUp => self.scroll_log(-page),
                First => self.scroll_log(isize::MIN / 2),
                Last => self.scroll_log(isize::MAX / 2),
                FollowLog => {
                    if let Some(log) = self.log.as_mut() {
                        log.follow = !log.follow;
                        if log.follow {
                            log.scroll = log.max_scroll();
                        }
                    }
                }
                StopJob => {
                    if let Some(id) = self.log.as_ref().map(|l| l.id.clone()) {
                        self.ask_stop(&id);
                    }
                }
                Back => {
                    self.view = View::Jobs;
                    self.log = None;
                }
                Jobs => self.open_jobs_view(),
                ClearJobs => self.clear_finished(),
                _ => {}
            }
            return true;
        }
        let n = self.jobs.jobs.len();
        let page = 10;
        let select = |delta: isize, app: &mut App| {
            app.jobs_selected = (app.jobs_selected as isize + delta).clamp(0, n.saturating_sub(1) as isize) as usize;
        };
        match action {
            MoveDown => select(1, self),
            MoveUp => select(-1, self),
            HalfPageDown => select(page, self),
            HalfPageUp => select(-page, self),
            First => select(isize::MIN / 2, self),
            Last => select(isize::MAX / 2, self),
            Open => self.open_log(),
            Back | Jobs => {
                self.view = View::Dashboard;
            }
            StopJob => match self.selected_job().map(|j| (j.id().to_string(), j.state)) {
                Some((id, JobState::Running)) => self.ask_stop(&id),
                Some((id, JobState::Queued)) => {
                    let pr = self.jobs.get(&id).map(|j| number(&j.record.pr)).unwrap_or_default();
                    self.jobs.jobs.retain(|j| j.id() != id);
                    self.info(format!("Took the job of {pr} off the queue"));
                }
                Some(_) => self.info("That job has ended: c clears the finished jobs"),
                None => {}
            },
            ClearJobs => self.clear_finished(),
            FollowLog => self.open_log(),
            _ => {}
        }
        true
    }

    fn open_log(&mut self) {
        let Some(job) = self.selected_job() else { return };
        let follow = job.state.is_active();
        self.log = Some(LogView { id: job.id().to_string(), follow, ..LogView::default() });
        self.view = View::Log;
        self.read_log();
    }

    /// Reads the open log again when it changed.
    fn read_log(&mut self) {
        let (Some(ctx), Some(log)) = (self.jobs_ctx.as_ref(), self.log.as_mut()) else { return };
        let size = std::fs::metadata(ctx.store.file(&log.id, "log")).map_or(0, |m| m.len());
        if size == log.size && !log.lines.is_empty() {
            return;
        }
        log.size = size;
        log.lines = ctx.store.log_tail(&log.id, LOG_BYTES).lines().map(launcher::clean_line).collect();
        if log.follow {
            log.scroll = log.max_scroll();
        }
    }

    fn scroll_log(&mut self, delta: isize) {
        let Some(log) = self.log.as_mut() else { return };
        let max = log.max_scroll();
        log.scroll = (log.scroll as isize + delta).clamp(0, max as isize) as usize;
        // Scrolling up leaves follow mode; reaching the end does not turn it on (F does).
        if delta < 0 {
            log.follow = false;
        }
    }

    // ── K and c ─────────────────────────────────────────────────────────────

    pub(crate) fn ask_stop(&mut self, id: &str) {
        match self.jobs.get(id).map(|j| j.state) {
            Some(JobState::Running) => self.dialog = Some(Dialog::StopJob { id: id.to_string(), selected: 0 }),
            Some(JobState::Queued) => {
                self.jobs.jobs.retain(|j| j.id() != id);
                self.info("Took the job off the queue");
            }
            Some(_) => self.info("That job has ended"),
            None => {}
        }
    }

    /// Stops a running job: its record says so first (so its end reads as stopped, not failed or lost), then its
    /// process group gets SIGTERM, then SIGKILL, in a worker.
    fn stop_job(&mut self, id: &str) {
        let Some(job) = self.jobs.get_mut(id).filter(|j| j.state == JobState::Running) else { return };
        job.record.stop_requested = true;
        let (pgid, record) = (job.record.pgid, job.record.clone());
        if let Some(ctx) = &self.jobs_ctx {
            let _ = ctx.store.save(&record);
        }
        self.effects.push(Effect::StopJob { pgid });
        self.info(format!("Stopping the {} of {}", record.kind.name(), number(&record.pr)));
    }

    /// `c`: forgets the finished jobs and deletes their files.
    pub(crate) fn clear_finished(&mut self) {
        let finished: Vec<String> =
            self.jobs.jobs.iter().filter(|j| !j.state.is_active()).map(|j| j.id().to_string()).collect();
        if let Some(ctx) = &self.jobs_ctx {
            for id in &finished {
                ctx.store.remove(id);
            }
        }
        self.jobs.jobs.retain(|j| j.state.is_active());
        self.awaiting.retain(|(id, _)| !finished.contains(id));
        self.jobs_selected = self.jobs_selected.min(self.jobs.jobs.len().saturating_sub(1));
        if self.log.as_ref().is_some_and(|l| finished.contains(&l.id)) {
            self.log = None;
            self.view = View::Jobs;
        }
        let n = finished.len();
        self.info(format!("Cleared {n} finished job{}", if n == 1 { "" } else { "s" }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::WorkerMsg;
    use crate::config::Config;
    use crate::keys::Keymap;
    use crate::theme::{Mode, Theme};
    use crossterm::event::KeyModifiers;

    fn app() -> App {
        let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
        let status = r#"{"schema":1,"prs":[{"key":"github.com/o/r#1","url":"https://github.com/o/r/pull/1",
            "label":"early","rounds":[{"round":1,"blocking":3,"at":"2020-01-01T00:00:00Z"}]}]}"#;
        app.set_status(crate::model::parse_status(status).unwrap());
        app
    }

    fn key(c: char) -> KeyEvent {
        KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    /// Without the CLI (fixtures), `r` says why it does nothing; `q` quits at once without jobs.
    #[test]
    fn no_jobs_without_the_cli() {
        let mut app = app();
        app.handle_key(key('r'));
        assert!(app.dialog.is_none() && app.effects.is_empty());
        assert!(app.message.as_ref().unwrap().text.starts_with("Jobs need the CLI"));
        app.handle_key(key('q'));
        assert!(app.should_quit);
    }

    /// A posted round that ends while a refresh runs, one that started before its end: its toast waits for the refresh
    /// after that one, which starts when it answers.
    #[test]
    fn a_rounds_toast_waits_for_a_status_read_after_its_end() {
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-jobs-app-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(dir.clone()).unwrap();
        let mut dead = std::process::Command::new("true").spawn().unwrap();
        dead.wait().unwrap();
        let record = JobRecord {
            id: "1-1-1".into(),
            kind: JobKind::Round,
            pr: "github.com/o/r#1".into(),
            url: String::new(),
            account: None,
            login: None,
            argv: vec!["gh".into()],
            started_at: 1,
            pid: dead.id(),
            pgid: dead.id(),
            stop_requested: false,
            notified: false,
        };
        store.save(&record).unwrap();
        std::fs::write(store.file("1-1-1", "exit"), "0\n").unwrap();
        let mut app = app();
        app.start();
        // The refresh running began before the job ended.
        app.refresh_started_at = 0;
        app.enable_jobs(store.clone(), vec!["gh".into()]);
        assert_eq!(app.jobs.jobs[0].state, JobState::Done);
        assert!(app.toasts.is_empty());
        let status = app.status.clone().unwrap();
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status.clone()) });
        assert!(app.toasts.is_empty(), "that status was read before the round ended");
        assert!(app.refreshing && app.effects.last() == Some(&Effect::Refresh));
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        assert_eq!(app.toasts.len(), 1);
        assert_eq!(app.toasts[0].toast.text, "Round 1 posted · #1 · blocking 3 · early");
        assert!(store.records()[0].notified);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_job_command() {
        let cli = vec!["gh".to_string(), "pr-review".to_string()];
        let url = "https://github.com/o/r/pull/1";
        assert_eq!(
            job_argv(&cli, url, Some("me"), None, JobKind::Round, false).join(" "),
            "gh pr-review https://github.com/o/r/pull/1 -y -u me"
        );
        assert_eq!(
            job_argv(&cli, url, None, Some("m/x"), JobKind::Preview, true).join(" "),
            "gh pr-review https://github.com/o/r/pull/1 -y --model m/x --no-post --force-round"
        );
        let argv = vec!["/opt/my tools/gh-pr-review".to_string(), "it's".to_string(), "-y".to_string()];
        assert_eq!(shell_line(&argv), r#"'/opt/my tools/gh-pr-review' 'it'\''s' -y"#);
    }
}
