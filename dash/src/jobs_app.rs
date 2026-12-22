//! The app's side of jobs: `r` and `p` (the loop check, then a confirm dialog), the Jobs view and the log, `K`, `c`,
//! quitting with jobs running, and what a job's end does (a toast, a refresh).
//!
//! The jobs worker (`jobs_worker.rs`) owns the jobs folder and the processes: this side sends it commands and keeps
//! what it tells (`JobsMsg`): the jobs, their ends, the open log. No file or process call for jobs runs on the UI
//! thread. A job's end refreshes the status. A posted round refreshes the PR's detail independently; its toast still
//! waits for a status started after the round ended, as its numbers come from there.

use crate::Event;
use crate::app::{App, CheckRequest, Effect, View};
use crate::cli::pr_url;
use crate::config::Notify;
use crate::jobs::{self, CheckAnswer, Job, JobKind, JobRecord, JobState, SavedPreview, Toast};
use crate::jobs_worker::{Admission, GRACE, JobCmd, JobsHandle, JobsMsg};
use crate::keys::{Action, KeyChord};
use crate::model::{MergeCheck, PrRef};
use crossterm::event::{KeyCode, KeyEvent};
use std::path::PathBuf;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// How long a toast stays.
pub const TOAST: Duration = Duration::from_secs(8);
/// The most toasts on screen at once; more wait their turn.
pub const MAX_TOASTS: usize = 3;

pub fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

/// What jobs need: the worker, and the CLI they run.
pub struct JobsCtx {
    pub handle: JobsHandle,
    pub cli: Vec<String>,
}

/// Numbers the jobs of this process: with its PID, a job ID no other dashboard (process) makes.
static NEXT_JOB: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

fn new_job_id() -> String {
    let seq = NEXT_JOB.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("{}-{}-{seq}", unix_now(), std::process::id())
}

/// A toast on screen until `until`; `job`: the job whose end it shows.
#[derive(Debug, Clone)]
pub struct ToastMsg {
    pub toast: Toast,
    pub until: Instant,
    pub job: Option<String>,
}

/// A job's log, full screen.
#[derive(Debug, Clone, Default)]
pub struct LogView {
    pub id: String,
    pub lines: Vec<String>,
    /// The log's size when it was read.
    pub size: u64,
    /// The first screen row shown: the log is wrapped to the screen's width, a line taking as many rows as it needs.
    pub scroll: usize,
    /// At the end, and kept there as lines come.
    pub follow: bool,
    /// Written by the renderer: the rows the log takes at the screen's width, and how many show.
    pub rows: usize,
    pub view_height: usize,
}

impl LogView {
    pub fn max_scroll(&self) -> usize {
        self.rows.saturating_sub(self.view_height.max(1))
    }
}

/// A dialog's buttons do one of these.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Choice {
    /// Start the job; `force`: past the check that stopped it (`--force-round`, or `--skip-merge-check` for a PR GitHub
    /// can't merge).
    Start {
        force: bool,
    },
    /// Post the merge check's notice the dialog shows, instead of a round: `notice --revision`.
    PostNotice,
    Publish,
    Stop,
    /// Take a queued job off the queue.
    Unqueue,
    Quit,
    /// Ask an agent about the PR instead (the loop check's stop).
    AskAgent,
    /// Add the PR to the config's ignore list.
    Mute,
    /// `:mute-stale`: add the checked PRs to the config's ignore list.
    MuteAll,
    /// Open the agent or the shell in the review worktree, warned that it is the tool's.
    Open,
    /// Approve the shepherd's draft: `shepherd approve <id> -y`, which posts it.
    Approve,
    /// Take a PR's lane off hold.
    LaneUnhold,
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
    ReadingPreview {
        id: u64,
        job: String,
    },
    PostPreview {
        job: String,
        key: String,
        preview: Box<SavedPreview>,
        selected: usize,
    },
    /// Stop the job `id`, or take it off the queue (`queued`): bound to the job and to what it was when asked.
    StopJob {
        id: String,
        queued: bool,
        /// Why it is asked again: the job started while the dialog to take it off the queue was open.
        note: Option<String>,
        selected: usize,
    },
    Quit {
        selected: usize,
    },
    /// A worker prepares an action (`a`: the brief; `d`: the delta); `id` tells its answer from an earlier one's.
    Working {
        id: u64,
        title: String,
        text: String,
    },
    /// The action needs the PR's review worktree, and there is none (`path`: the one the CLI named, gone since).
    NoWorktree {
        key: String,
        need: crate::actions_app::NeedsWorktree,
        path: Option<String>,
    },
    /// `x`: add the PR's key to the ignore list of the config file `path`.
    Mute {
        key: String,
        path: String,
        selected: usize,
    },
    /// `:mute-stale`: add the checked PRs' `keys` to the ignore list of the config file `path`.
    MuteStale {
        keys: Vec<String>,
        path: String,
        selected: usize,
    },
    /// `a`, `w`: the review worktree `path` is the tool's, and the next round or preview resets it.
    Session {
        key: String,
        need: crate::actions_app::NeedsWorktree,
        path: String,
        selected: usize,
    },
    /// `H` on a PR held through its lane: take the lane off hold (`note`: the lane's).
    LaneUnhold {
        key: String,
        lane: String,
        note: Option<String>,
        selected: usize,
    },
    /// `A`: the shepherd's draft, its target, account and exact text, before it is posted.
    Approve {
        draft: Box<crate::model::Proposal>,
        selected: usize,
    },
}

#[derive(Debug, Clone)]
pub struct Launch {
    pub id: String,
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

    /// The merge check's answer when GitHub can't merge the PR as it is (8).
    pub fn not_mergeable(&self) -> Option<&MergeCheck> {
        static NONE: MergeCheck = MergeCheck {
            verdict: String::new(),
            reason: None,
            status: None,
            head: None,
            base: None,
            branch: None,
            author: None,
            notice: None,
            revision: None,
            told: None,
        };
        match &self.check {
            Ok(a) if a.code == 8 => Some(a.decision.merge.as_ref().unwrap_or(&NONE)),
            _ => None,
        }
    }

    /// The notice a round's dialog offers to post, with its revision: when GitHub can't merge the PR and the author
    /// has not been given it yet. A preview posts nothing.
    pub fn notice(&self) -> Option<(&str, &str)> {
        if self.kind != JobKind::Round {
            return None;
        }
        self.not_mergeable()?.postable()
    }

    /// Whether the job runs with `--force-round`: past a loop-check stop or no new commits, also under a merge check
    /// that stopped it first (the loop check's decision says).
    pub fn force_round(&self) -> bool {
        self.forced()
            || (self.not_mergeable().is_some()
                && matches!(&self.check, Ok(a) if matches!(a.decision.decision.as_deref(), Some("stop" | "nothing-new"))))
    }
}

/// How much of a dialog's text shows: it scrolls (`j`/`k`) above the buttons, which always show. Written by the
/// renderer; `seen_all` once every row of the text has been drawn on screen (`drew`), not when the scroll reaches the
/// end: `G` jumps there over rows never drawn.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DialogView {
    pub scroll: usize,
    /// The text's rows at the dialog's width, and how many show.
    pub rows: usize,
    pub height: usize,
    pub seen_all: bool,
    /// The rows drawn so far, `[start, end)`, merged and sorted: of the text and the screen size `layout` names.
    drawn: Vec<(usize, usize)>,
    layout: Option<u64>,
}

impl DialogView {
    pub fn max_scroll(&self) -> usize {
        self.rows.saturating_sub(self.height)
    }

    /// The renderer drew the rows `start..end` of the text, laid out as `layout` says (a digest of the text and the
    /// screen's size): `seen_all` once those drawn cover every row. Another text or size counts again from none.
    pub fn drew(&mut self, layout: u64, start: usize, end: usize) {
        if self.layout != Some(layout) {
            self.layout = Some(layout);
            self.drawn.clear();
            self.seen_all = false;
        }
        if start < end {
            self.drawn.push((start, end));
            self.drawn.sort_unstable();
            let mut merged: Vec<(usize, usize)> = Vec::with_capacity(self.drawn.len());
            for &(s, e) in &self.drawn {
                match merged.last_mut() {
                    Some(last) if s <= last.1 => last.1 = last.1.max(e),
                    _ => merged.push((s, e)),
                }
            }
            self.drawn = merged;
        }
        self.seen_all = self.rows == 0 || matches!(self.drawn[..], [(0, e)] if e >= self.rows);
    }
}

impl Dialog {
    /// The buttons, as (label, choice).
    pub fn buttons(&self) -> Vec<(&'static str, Choice)> {
        match self {
            Dialog::Checking { .. } | Dialog::ReadingPreview { .. } => vec![("Cancel", Choice::Cancel)],
            Dialog::PostPreview { .. } => vec![("Post review", Choice::Publish), ("Cancel", Choice::Cancel)],
            Dialog::Launch(l) => match &l.check {
                Err(_) => vec![("Close", Choice::Cancel)],
                Ok(a) if a.code == 3 => vec![
                    ("Run anyway", Choice::Start { force: true }),
                    ("Ask an agent", Choice::AskAgent),
                    ("Cancel", Choice::Cancel),
                ],
                Ok(_) if l.notice().is_some() => vec![
                    ("Post notice", Choice::PostNotice),
                    ("Review anyway", Choice::Start { force: true }),
                    ("Cancel", Choice::Cancel),
                ],
                Ok(_) if l.not_mergeable().is_some() && l.kind == JobKind::Round => {
                    vec![("Review anyway", Choice::Start { force: true }), ("Cancel", Choice::Cancel)]
                }
                Ok(_) if l.not_mergeable().is_some() => {
                    vec![("Preview anyway", Choice::Start { force: true }), ("Cancel", Choice::Cancel)]
                }
                Ok(_) if l.forced() => vec![("Run anyway", Choice::Start { force: true }), ("Cancel", Choice::Cancel)],
                Ok(_) => vec![("Start", Choice::Start { force: false }), ("Cancel", Choice::Cancel)],
            },
            Dialog::StopJob { queued: true, .. } => vec![("Remove", Choice::Unqueue), ("Cancel", Choice::Cancel)],
            Dialog::StopJob { .. } => vec![("Stop", Choice::Stop), ("Cancel", Choice::Cancel)],
            Dialog::Quit { .. } => vec![("Quit", Choice::Quit), ("Cancel", Choice::Cancel)],
            Dialog::Working { .. } => vec![("Cancel", Choice::Cancel)],
            Dialog::NoWorktree { .. } => vec![("Close", Choice::Cancel)],
            Dialog::Mute { .. } => vec![("Mute", Choice::Mute), ("Cancel", Choice::Cancel)],
            Dialog::MuteStale { .. } => vec![("Mute", Choice::MuteAll), ("Cancel", Choice::Cancel)],
            Dialog::Session { need, .. } => vec![(need.open(), Choice::Open), ("Cancel", Choice::Cancel)],
            Dialog::LaneUnhold { .. } => vec![("Lane off hold", Choice::LaneUnhold), ("Cancel", Choice::Cancel)],
            // A text that could not be read can't be approved here: what it posts would not be on screen.
            Dialog::Approve { draft, .. } if !draft.approvable() => vec![("Close", Choice::Cancel)],
            Dialog::Approve { .. } => vec![("Approve", Choice::Approve), ("Cancel", Choice::Cancel)],
        }
    }

    pub fn selected(&self) -> usize {
        match self {
            Dialog::Checking { .. }
            | Dialog::ReadingPreview { .. }
            | Dialog::Working { .. }
            | Dialog::NoWorktree { .. } => 0,
            Dialog::Launch(l) => l.selected,
            Dialog::StopJob { selected, .. }
            | Dialog::Quit { selected }
            | Dialog::Mute { selected, .. }
            | Dialog::MuteStale { selected, .. }
            | Dialog::Session { selected, .. }
            | Dialog::LaneUnhold { selected, .. }
            | Dialog::Approve { selected, .. }
            | Dialog::PostPreview { selected, .. } => *selected,
        }
    }

    fn select(&mut self, i: usize) {
        match self {
            Dialog::Checking { .. }
            | Dialog::ReadingPreview { .. }
            | Dialog::Working { .. }
            | Dialog::NoWorktree { .. } => {}
            Dialog::Launch(l) => l.selected = i,
            Dialog::StopJob { selected, .. }
            | Dialog::Quit { selected }
            | Dialog::Mute { selected, .. }
            | Dialog::MuteStale { selected, .. }
            | Dialog::Session { selected, .. }
            | Dialog::LaneUnhold { selected, .. }
            | Dialog::Approve { selected, .. }
            | Dialog::PostPreview { selected, .. } => *selected = i,
        }
    }
}

/// The command a job runs: the CLI, the PR, `-y` (a loop-check stop then exits 3 instead of asking), the account,
/// the model when `dash.model` sets one, `--no-post` for a preview, `--force-round` when asked (`App::launch_argv` adds
/// the merge check's flag). The shepherd's:
/// `shepherd --pr <URL> -u <login> [--model <id>]`.
pub fn job_argv(
    cli: &[String],
    url: &str,
    account: Option<&str>,
    model: Option<&str>,
    kind: JobKind,
    force: bool,
) -> Vec<String> {
    let mut argv: Vec<String> = cli.to_vec();
    if kind == JobKind::Shepherd {
        // It drafts and posts nothing: no loop check, no -y (it never asks), no --force-round.
        argv.extend(["shepherd".into(), "--pr".into(), url.to_string()]);
        if let Some(login) = account {
            argv.extend(["-u".into(), login.to_string()]);
        }
        if let Some(model) = model {
            argv.extend(["--model".into(), model.to_string()]);
        }
        return argv;
    }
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

fn job_record(id: String, kind: JobKind, key: &str, url: &str, login: Option<String>, argv: Vec<String>) -> JobRecord {
    JobRecord {
        id,
        kind,
        pr: key.to_string(),
        url: url.to_string(),
        account: login.clone(),
        login,
        argv,
        source_preview: None,
        started_at: unix_now(),
        pid: 0,
        pgid: 0,
        proc_start: None,
        stop_requested: false,
        notified: false,
        external: false,
        has_preview: false,
    }
}

/// `#823`: how toasts and messages name a PR.
fn number(key: &str) -> String {
    format!("#{}", PrRef::parse(key).number)
}

/// `the round of #823`.
fn what(job: &Job) -> String {
    format!("the {} of {}", job.record.kind.name(), number(&job.record.pr))
}

impl App {
    /// Turns jobs on: `dir` is the jobs folder, `cli` the CLI's argv; the jobs worker answers on `events`. It reads the
    /// jobs found in the folder: the running ones, and the ended ones whose end shows once. Call it after `start`, so
    /// that the first refresh counts for the jobs that ended while no dashboard ran.
    pub fn enable_jobs(&mut self, dir: PathBuf, cli: Vec<String>, events: Sender<Event>) {
        let handle = JobsHandle::spawn(dir, self.config.max_jobs, events);
        self.jobs_ctx = Some(JobsCtx { handle, cli });
    }

    pub fn jobs_enabled(&self) -> bool {
        self.jobs_ctx.is_some()
    }

    pub(crate) fn send_job(&self, cmd: JobCmd) {
        if let Some(ctx) = &self.jobs_ctx {
            ctx.handle.send(cmd);
        }
    }

    /// On quit: the stops under way finish (SIGKILL included, at most `GRACE`); the jobs left running are not waited
    /// for. True when there was none, or they finished.
    pub fn shutdown_jobs(&mut self) -> bool {
        self.jobs_ctx.as_ref().is_none_or(|ctx| ctx.handle.shutdown(GRACE + Duration::from_secs(2)))
    }

    /// The running jobs whose stop is under way.
    pub fn stopping(&self) -> usize {
        self.jobs.jobs.iter().filter(|j| j.state == JobState::Running && j.record.stop_requested).count()
    }

    // ── what the worker tells ───────────────────────────────────────────────

    pub(crate) fn jobs_msg(&mut self, msg: JobsMsg) {
        match msg {
            JobsMsg::Jobs(jobs) => {
                self.jobs.jobs = jobs;
                self.jobs_selected = self.jobs_selected.min(self.jobs.jobs.len().saturating_sub(1));
                if let Some(id) = self.log.as_ref().map(|l| l.id.clone())
                    && self.jobs.get(&id).is_none()
                {
                    self.close_log("Closed the log: that job is gone");
                    self.closed_log = Some(id);
                }
            }
            JobsMsg::Ended(ids) => {
                for id in ids {
                    self.job_ended(&id);
                }
            }
            JobsMsg::Admitted { id, admission } => {
                let Some(pos) = self.admitting.iter().position(|(i, _, _)| *i == id) else { return };
                let (_, key, kind) = self.admitting.remove(pos);
                let what = format!("The {} of {}", kind.name(), number(&key));
                match admission {
                    Admission::Running => self.info(format!("{what} runs · J shows the jobs")),
                    Admission::Queued(n) => self.info(format!("{what} is queued: {n} jobs run (dash.max_jobs)")),
                    Admission::Refused(why) if why.is_empty() => {}
                    Admission::Refused(why) => self.warn(why),
                }
            }
            JobsMsg::Unqueued { id } => {
                let pr = self.unqueued_pr.take().filter(|(i, _)| *i == id).map(|(_, pr)| pr).unwrap_or_default();
                let text = format!("Took the job of {pr} off the queue");
                if self.closed_log.take().is_some_and(|l| l == id) {
                    self.info(format!("{text}: its log closed"));
                } else {
                    self.info(text);
                }
            }
            JobsMsg::NotQueued { id, state } => match state {
                // It started while the dialog was open: removing it from the queue is not stopping it. Ask that.
                Some(JobState::Running) => {
                    let note = "It started while you were asked: it is running now.".to_string();
                    self.set_dialog(Some(Dialog::StopJob { id, queued: false, note: Some(note), selected: 1 }));
                }
                Some(_) => self.info("That job has ended"),
                None => {}
            },
            JobsMsg::Stopping { id } => {
                let what = self.jobs.get(&id).map(what).unwrap_or_else(|| "the job".into());
                self.info(format!("Stopping {what}"));
            }
            JobsMsg::StopRefused { why, .. } => self.warn(why),
            JobsMsg::Cleared { cleared, failed } => {
                self.awaiting.retain(|(id, _)| !cleared.contains(id));
                self.inbox.awaiting.retain(|(id, _)| !cleared.contains(id));
                if self.log.as_ref().is_some_and(|l| cleared.contains(&l.id)) {
                    self.log = None;
                    self.view = View::Jobs;
                }
                let n = cleared.len();
                let mut text = format!("Cleared {n} finished job{}", if n == 1 { "" } else { "s" });
                if failed.is_empty() {
                    self.info(text);
                } else {
                    let names: Vec<String> = failed
                        .iter()
                        .map(|(id, e)| {
                            let name = self.jobs.get(id).map(what).unwrap_or_else(|| id.clone());
                            format!("{name} ({e})")
                        })
                        .collect();
                    text.push_str(&format!("; could not clear {}", names.join(", ")));
                    self.warn(text);
                }
            }
            JobsMsg::Log { id, lines, size } => {
                if let Some(log) = self.log.as_mut().filter(|l| l.id == id) {
                    log.lines = lines;
                    log.size = size;
                }
            }
            JobsMsg::Warn(text) => self.warn(text),
        }
    }

    /// Leaves the log view for the Jobs view, saying why.
    fn close_log(&mut self, why: &str) {
        self.log = None;
        if self.view == View::Log {
            self.view = View::Jobs;
        }
        self.send_job(JobCmd::WatchLog(None));
        self.info(why.to_string());
    }

    /// A job ended: refresh the status, and show its end once, a posted round's after that refresh.
    fn job_ended(&mut self, id: &str) {
        let Some(job) = self.jobs.get(id).cloned() else { return };
        if job.record.notified {
            return;
        }
        let ended_at = job.ended_at.unwrap_or_else(unix_now);
        let epoch = self.refresh_after(ended_at);
        // A shepherd's drafts: its toast waits for the inbox read after its end, or shows now when the last one read is.
        if job.record.kind == JobKind::Shepherd && job.state == JobState::Done {
            match self.inbox_after(ended_at) {
                Some(read) => self.inbox.awaiting.push((id.to_string(), read)),
                None => self.show_shepherd_toast(id, true),
            }
        } else if jobs::toast_needs_refresh(&job) {
            self.invalidate_show(&job.record.pr);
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

    /// Shows a job's end; it is marked shown in its record once it is on screen.
    fn show_job_toast(&mut self, id: &str, with_status: bool) {
        let Some(job) = self.jobs.get(id).cloned() else { return };
        if job.record.notified || self.toasts.iter().chain(&self.toast_queue).any(|t| t.job.as_deref() == Some(id)) {
            return;
        }
        let pr = self.status.as_ref().and_then(|s| s.find_icase(&job.record.pr)).filter(|_| with_status);
        self.queue_toast(jobs::toast(&job, pr), Some(id.to_string()));
    }

    /// A shepherd job's end, with the drafts the inbox read after it lists (none when that read failed: the log says).
    pub(crate) fn show_shepherd_toast(&mut self, id: &str, with_inbox: bool) {
        let Some(job) = self.jobs.get(id).cloned() else { return };
        if job.record.notified || self.toasts.iter().chain(&self.toast_queue).any(|t| t.job.as_deref() == Some(id)) {
            return;
        }
        let before = self.inbox.before.remove(id).unwrap_or_default();
        let toast = if with_inbox {
            jobs::shepherd_toast(&job, &self.inbox.for_pr(&job.record.pr), &before)
        } else {
            jobs::toast(&job, None)
        };
        self.queue_toast(toast, Some(id.to_string()));
    }

    pub fn push_toast(&mut self, toast: Toast) {
        self.queue_toast(toast, None);
    }

    /// Queues a toast: it shows when fewer than `MAX_TOASTS` are on screen, else when one goes.
    fn queue_toast(&mut self, toast: Toast, job: Option<String>) {
        self.toast_queue.push_back(ToastMsg { toast, until: Instant::now(), job });
        self.present_toasts(Instant::now());
    }

    /// Puts queued toasts on screen while there is room: each with its alert (`dash.notify`), and its job's record
    /// marked shown.
    pub(crate) fn present_toasts(&mut self, now: Instant) {
        while self.toasts.len() < MAX_TOASTS
            && let Some(mut t) = self.toast_queue.pop_front()
        {
            match self.config.notify {
                Notify::Toast => {}
                Notify::Bell => self.alerts.push("\x07".into()),
                Notify::Desktop => {
                    let text: String = t.toast.text.chars().filter(|c| !c.is_control()).collect();
                    self.alerts.push(format!("\x1b]9;gh pr-review: {text}\x07"));
                }
            }
            t.until = now + TOAST;
            if let Some(id) = &t.job {
                if let Some(job) = self.jobs.get_mut(id) {
                    job.record.notified = true;
                }
                self.send_job(JobCmd::Notified(id.clone()));
            }
            self.toasts.push(t);
        }
    }

    // ── r and p ─────────────────────────────────────────────────────────────

    /// Opens a dialog (or closes it): its view starts at the top, unseen.
    pub(crate) fn set_dialog(&mut self, dialog: Option<Dialog>) {
        self.dialog = dialog;
        self.dialog_view = DialogView::default();
    }

    /// The PR's job, queued or running, or being admitted: (kind, state title).
    fn pr_job(&self, key: &str) -> Option<(JobKind, String)> {
        if let Some(j) = self.jobs.active_for(key) {
            return Some((j.record.kind, j.state.title()));
        }
        self.admitting
            .iter()
            .find(|(_, k, _)| k.eq_ignore_ascii_case(key))
            .map(|(_, _, kind)| (*kind, "starting".to_string()))
    }

    /// `r` and `p`: the loop check first, in the dialog.
    pub(crate) fn start_job_dialog(&mut self, kind: JobKind) {
        if !self.jobs_enabled() {
            self.warn("Jobs need the CLI: not with --fixtures, nor without a state folder");
            return;
        }
        let Some(pr) = self.selected_pr() else { return };
        let (key, url, account) = (pr.key.clone(), pr.url.clone(), pr.account.clone());
        if let Some((kind, state)) = self.pr_job(&key) {
            let text = format!("{} already has a {} {state}", pr.pr_ref().short(), kind.name());
            self.warn(text);
            return;
        }
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.set_dialog(Some(Dialog::Checking { id, kind, key: key.clone() }));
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
        let launch = Launch { id: new_job_id(), kind, key, url, check, selected: 0 };
        let mut dialog = Dialog::Launch(Box::new(launch));
        // Past a stop or on the same commit, Cancel (the last button) is the default; so it is for a PR GitHub can't
        // merge, unless the dialog offers its notice.
        if matches!(&dialog, Dialog::Launch(l) if l.forced() || (l.not_mergeable().is_some() && l.notice().is_none())) {
            let last = dialog.buttons().len() - 1;
            dialog.select(last);
        }
        self.set_dialog(Some(dialog));
    }

    /// The command the dialog's job would run. Past a merge check that stopped it, with `--skip-merge-check`. A
    /// round otherwise has `--no-merge-notice`: should GitHub find the PR can't be merged by the time it runs, it
    /// stops without posting a notice nobody saw (the dialog shows it, and posts it, only after a check that says so).
    pub fn launch_argv(&self, launch: &Launch) -> Vec<String> {
        let cli = self.jobs_ctx.as_ref().map(|c| c.cli.clone()).unwrap_or_default();
        let account = launch.check.as_ref().ok().map(|a| a.login.as_str());
        let mut argv =
            job_argv(&cli, &launch.url, account, self.config.model.as_deref(), launch.kind, launch.force_round());
        if launch.not_mergeable().is_some() {
            argv.push("--skip-merge-check".into());
        } else if launch.kind == JobKind::Round {
            argv.push("--no-merge-notice".into());
        }
        if launch.kind == JobKind::Preview {
            argv.extend(["--preview-id".into(), launch.id.clone()]);
        }
        argv
    }

    /// The command that posts the notice the dialog shows, exactly: `notice <PR> -u <login> -y --revision <rev>`.
    pub fn notice_argv(&self, launch: &Launch) -> Option<Vec<String>> {
        let (_, revision) = launch.notice()?;
        let login = &launch.check.as_ref().ok()?.login;
        let mut argv = self.jobs_ctx.as_ref().map(|c| c.cli.clone()).unwrap_or_default();
        argv.extend([
            "notice".into(),
            launch.url.clone(),
            "-u".into(),
            login.clone(),
            "-y".into(),
            "--revision".into(),
            revision.to_string(),
        ]);
        Some(argv)
    }

    fn launch(&mut self, launch: Launch) {
        let argv = self.launch_argv(&launch);
        let login = launch.check.as_ref().ok().map(|a| a.login.clone());
        self.enqueue(job_record(launch.id, launch.kind, &launch.key, &launch.url, login, argv));
    }

    fn post_notice(&mut self, launch: Launch) {
        let Some(argv) = self.notice_argv(&launch) else { return };
        let login = launch.check.as_ref().ok().map(|a| a.login.clone());
        self.enqueue(job_record(launch.id, JobKind::Notice, &launch.key, &launch.url, login, argv));
    }

    /// `s`: the shepherd on the selected PR, as a job, as the account that listed it, with `dash.model` when it is set.
    /// No confirm: it drafts, and posts nothing (`A` approves a draft, after its own). One job per PR, as for rounds.
    pub(crate) fn run_shepherd(&mut self) {
        if !self.jobs_enabled() {
            self.warn("Jobs need the CLI: not with --fixtures, nor without a state folder");
            return;
        }
        let Some(pr) = self.selected_pr() else { return };
        let (key, short) = (pr.key.clone(), pr.pr_ref().short());
        let url = if pr.url.is_empty() { pr_url(&pr.key) } else { pr.url.clone() };
        let Some(login) = pr.account.clone().filter(|a| !a.is_empty()) else {
            self.warn(format!("No account lists {short}: can't tell whose PR the shepherd would read"));
            return;
        };
        if let Some((kind, state)) = self.pr_job(&key) {
            self.warn(format!("{short} already has a {} {state}", kind.name()));
            return;
        }
        let cli = self.jobs_ctx.as_ref().map(|c| c.cli.clone()).unwrap_or_default();
        let argv = job_argv(&cli, &url, Some(&login), self.config.model.as_deref(), JobKind::Shepherd, false);
        self.enqueue(job_record(new_job_id(), JobKind::Shepherd, &key, &url, Some(login), argv));
    }

    /// Sends a job to the worker, which queues it (or refuses it: the PR has one).
    fn enqueue(&mut self, record: JobRecord) {
        let key = &record.pr;
        if let Some((kind, state)) = self.pr_job(key) {
            self.warn(format!("{} already has a {} {state}", PrRef::parse(key).short(), kind.name()));
            return;
        }
        if self.jobs_ctx.is_none() {
            return;
        }
        let kind = record.kind;
        if kind == JobKind::Shepherd {
            let known = self.inbox.for_pr(key).iter().map(|p| p.id.clone()).collect();
            self.inbox.before.insert(record.id.clone(), known);
        }
        let pr = number(key);
        self.admitting.push((record.id.clone(), key.clone(), kind));
        self.send_job(JobCmd::Enqueue(record));
        self.info(format!("Starting the {} of {pr}{}", kind.name(), self.theme.ellipsis()));
    }

    // ── dialogs ─────────────────────────────────────────────────────────────

    /// The `set_model` key of the `r`/`p` dialog, which it shows and takes: the first of the binding's keys that is one
    /// key (the dialog takes one key at a time: a sequence, `g m`, is neither shown nor taken there) and not one of the
    /// dialog's own (`y`, `j`, `esc`…, which keep their meaning). None: the dialog has no key for the model.
    pub fn dialog_model_key(&self) -> Option<KeyChord> {
        self.keymap.keys_for(Action::SetModel).into_iter().find_map(|keys| match keys {
            [k] if !dialog_own_key(k) => Some(*k),
            _ => None,
        })
    }

    pub(crate) fn dialog_key(&mut self, ev: KeyEvent) {
        let chord = KeyChord::from_event(&ev);
        // `m` (set_model): the rounds' model, from the dialog that shows it; its command follows.
        if matches!(&self.dialog, Some(Dialog::Launch(l)) if l.check.is_ok()) && self.dialog_model_key() == Some(chord)
        {
            self.open_model_input();
            return;
        }
        // The dialog's letters are plain ones: `ctrl+y` is not `y`.
        let code = match ev.code {
            KeyCode::Char(_) if !chord.mods.is_empty() => KeyCode::Null,
            code => code,
        };
        let Some(dialog) = self.dialog.as_mut() else { return };
        let buttons = dialog.buttons();
        let n = buttons.len();
        let view = &mut self.dialog_view;
        // Only the renderer marks rows seen (`DialogView::drew`): a key moves the scroll, nothing else.
        let scroll = |view: &mut DialogView, delta: isize| {
            view.scroll = (view.scroll as isize + delta).clamp(0, view.max_scroll() as isize) as usize;
        };
        let page = (view.height / 2).max(1) as isize;
        let chosen = match code {
            KeyCode::Esc | KeyCode::Char('n') => Some(Choice::Cancel),
            KeyCode::Enter => Some(buttons[dialog.selected().min(n - 1)].1),
            // `y`: the dialog's action, whichever button is selected.
            KeyCode::Char('y') => Some(buttons[0].1),
            // `a`: ask an agent, where the dialog offers it.
            KeyCode::Char('a') if buttons.iter().any(|b| b.1 == Choice::AskAgent) => Some(Choice::AskAgent),
            KeyCode::Tab | KeyCode::Right | KeyCode::Char('l') => {
                dialog.select((dialog.selected() + 1) % n);
                None
            }
            KeyCode::BackTab | KeyCode::Left | KeyCode::Char('h') => {
                dialog.select((dialog.selected() + n - 1) % n);
                None
            }
            KeyCode::Down | KeyCode::Char('j') => {
                scroll(view, 1);
                None
            }
            KeyCode::Up | KeyCode::Char('k') => {
                scroll(view, -1);
                None
            }
            KeyCode::PageDown | KeyCode::Char(' ') => {
                scroll(view, page);
                None
            }
            KeyCode::PageUp => {
                scroll(view, -page);
                None
            }
            KeyCode::End | KeyCode::Char('G') => {
                scroll(view, isize::MAX / 2);
                None
            }
            _ => None,
        };
        let Some(choice) = chosen else { return };
        // A job starts, and a draft is posted, only once its whole dialog has been on screen: the command, the check,
        // what it does; the draft's exact text.
        if matches!(choice, Choice::Start { .. } | Choice::PostNotice | Choice::Approve | Choice::Publish)
            && !self.dialog_view.seen_all
        {
            self.warn("Read the whole dialog first: j or ↓ scrolls it");
            return;
        }
        // The command takes the model once it is saved.
        if matches!(choice, Choice::Start { .. }) && self.model_saving.is_some() {
            self.warn(format!("Saving the model{}: Start once it is saved", self.theme.ellipsis()));
            return;
        }
        let Some(dialog) = self.dialog.take() else { return };
        self.dialog_view = DialogView::default();
        match (choice, dialog) {
            (Choice::Start { .. }, Dialog::Launch(l)) => self.launch(*l),
            (Choice::PostNotice, Dialog::Launch(l)) => self.post_notice(*l),
            (Choice::Publish, Dialog::PostPreview { job, preview, .. }) => self.publish_preview(&job, &preview),
            (Choice::Stop, Dialog::StopJob { id, .. }) => self.send_job(JobCmd::Stop(id)),
            (Choice::Unqueue, Dialog::StopJob { id, .. }) => self.unqueue(id),
            (Choice::Quit, Dialog::Quit { .. }) => self.quit_now(),
            (Choice::AskAgent, Dialog::Launch(l)) => self.ask_agent_for(&l.key),
            (Choice::Mute, Dialog::Mute { key, .. }) => self.mute(&key),
            (Choice::MuteAll, Dialog::MuteStale { keys, .. }) => self.mute_all(keys),
            (Choice::Open, Dialog::Session { key, need, .. }) => self.open_session(&key, need),
            (Choice::LaneUnhold, Dialog::LaneUnhold { lane, .. }) => self.unhold_lane(lane),
            // Bound to what the dialog showed: the CLI posts only while the draft's revision is this one.
            (Choice::Approve, Dialog::Approve { draft, .. }) => {
                let revision = draft.revision.clone().unwrap_or_default();
                self.request_shepherd(crate::inbox_app::ShepherdOp::Approve { id: draft.id.clone(), revision })
            }
            _ => {}
        }
    }

    /// Takes a queued job off the queue, as confirmed. One that started meanwhile is not stopped: it is asked again.
    fn unqueue(&mut self, id: String) {
        let Some(job) = self.jobs.get(&id) else { return };
        if job.state == JobState::Running {
            let note = "It started while you were asked: it is running now.".to_string();
            self.set_dialog(Some(Dialog::StopJob { id, queued: false, note: Some(note), selected: 1 }));
            return;
        }
        self.unqueued_pr = Some((id.clone(), number(&job.record.pr)));
        self.send_job(JobCmd::Unqueue(id));
    }

    /// `q`: with dashboard jobs running or queued, ask first; running ones keep running (the ones being stopped are
    /// stopped first). Runs started outside the dashboard belong to their own terminal and do not block quitting.
    pub(crate) fn quit(&mut self) {
        if self.jobs.jobs.iter().any(|j| j.state.is_active() && !j.record.external) {
            self.set_dialog(Some(Dialog::Quit { selected: 0 }));
        } else {
            self.quit_now();
        }
    }

    /// The dashboard quits, once the model is saved when it is being saved, once the shepherd command asked for has
    /// answered, and once the PRs of `:mute-stale` are in the ignore list (`App::quitting`).
    fn quit_now(&mut self) {
        self.should_quit = true;
        if self.model_saving.is_some() {
            self.info(format!("Saving the model{}: quits once it is saved", self.theme.ellipsis()));
        } else if let Some((_, n)) = self.muting {
            let text = format!(
                "Muting {}{}: quits once they are in the ignore list",
                crate::mute_stale::prs(n),
                self.theme.ellipsis()
            );
            self.info(text);
        } else if !self.organizing.is_empty() {
            // A hold or a lane (`H`, `L`, `:lanes`) being written in the config.
            self.info(format!("Saving the config{}: quits once it is saved", self.theme.ellipsis()));
        } else if let Some((_, op)) = &self.inbox.busy {
            let what =
                if matches!(op, crate::inbox_app::ShepherdOp::Approve { .. }) { "Approving" } else { "Rejecting" };
            let text = format!("{what} {}{}: quits once it finishes", op.id(), self.theme.ellipsis());
            self.info(text);
        }
    }

    // ── the Jobs view and the log ───────────────────────────────────────────

    pub(crate) fn open_jobs_view(&mut self) {
        if self.view == View::Log {
            self.send_job(JobCmd::WatchLog(None));
        }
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
    /// quit, the rounds' model); the PR's actions do nothing here.
    pub(crate) fn dispatch_jobs_view(&mut self, action: Action) -> bool {
        use Action::*;
        if matches!(action, Help | Palette | Refresh | Quit | SetModel | Inbox) {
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
                    self.send_job(JobCmd::WatchLog(None));
                    self.view = View::Jobs;
                    self.log = None;
                }
                Jobs => self.open_jobs_view(),
                ClearJobs => self.clear_finished(),
                PostPreview => self.open_preview(),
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
            StopJob => {
                if let Some(id) = self.selected_job().map(|j| j.id().to_string()) {
                    self.ask_stop(&id);
                }
            }
            ClearJobs => self.clear_finished(),
            FollowLog => self.open_log(),
            PostPreview => self.open_preview(),
            _ => {}
        }
        true
    }

    fn preview_job(&self) -> Option<&Job> {
        if self.view == View::Log { self.log.as_ref().and_then(|l| self.jobs.get(&l.id)) } else { self.selected_job() }
    }

    pub fn can_open_preview(&self) -> bool {
        self.preview_job().is_some_and(|j| j.has_saved_preview() && !self.jobs.preview_published(j))
    }

    fn open_preview(&mut self) {
        let Some(job) = self.preview_job().filter(|j| j.has_saved_preview()) else {
            self.info("Select a finished review preview from this dashboard version");
            return;
        };
        if self.jobs.preview_published(job) {
            self.info("This preview was already posted");
            return;
        }
        let job_id = job.id().to_string();
        let url = job.record.url.clone();
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.set_dialog(Some(Dialog::ReadingPreview { id, job: job_id.clone() }));
        self.effects.push(Effect::ReadPreview { id, url, job: job_id });
    }

    pub(crate) fn preview_read(&mut self, id: u64, result: Result<SavedPreview, String>) {
        let Some(Dialog::ReadingPreview { id: current, job }) = &self.dialog else { return };
        if id != *current {
            return;
        }
        let job = job.clone();
        self.set_dialog(None);
        match (self.jobs.get(&job), result) {
            (Some(j), _) if self.jobs.preview_published(j) => self.info("This preview was already posted"),
            (Some(j), Ok(preview)) if j.has_saved_preview() && j.record.login.as_deref() == Some(&preview.account) => {
                let key = j.record.pr.clone();
                self.set_dialog(Some(Dialog::PostPreview { job, key, preview: Box::new(preview), selected: 1 }));
            }
            (_, Err(e)) => self.warn(e),
            _ => self.warn("The preview job or its GitHub account no longer matches"),
        }
    }

    fn publish_preview(&mut self, job: &str, preview: &SavedPreview) {
        let Some(j) = self.jobs.get(job).filter(|j| j.has_saved_preview()) else {
            self.warn("The preview job is no longer available");
            return;
        };
        if self.jobs.preview_published(j) {
            self.info("This preview was already posted");
            return;
        }
        let Some(ctx) = &self.jobs_ctx else { return };
        let mut argv = ctx.cli.clone();
        let key = j.record.pr.clone();
        let url = j.record.url.clone();
        argv.extend([
            "preview".into(),
            url.clone(),
            job.into(),
            "--post".into(),
            "--revision".into(),
            preview.revision.clone(),
            "-u".into(),
            preview.account.clone(),
            "-y".into(),
        ]);
        let mut record = job_record(new_job_id(), JobKind::Publish, &key, &url, Some(preview.account.clone()), argv);
        record.source_preview = Some(job.into());
        self.enqueue(record);
    }

    fn open_log(&mut self) {
        let Some(job) = self.selected_job() else { return };
        let (id, follow) = (job.id().to_string(), job.state.is_active());
        self.log = Some(LogView { id: id.clone(), follow, ..LogView::default() });
        self.view = View::Log;
        self.send_job(JobCmd::WatchLog(Some(id)));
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

    /// `K`: a confirm, bound to the job: stop it when it runs, take it off the queue when it waits.
    pub(crate) fn ask_stop(&mut self, id: &str) {
        match self.jobs.get(id).map(|j| j.state) {
            Some(state @ (JobState::Running | JobState::Queued)) => {
                let queued = state == JobState::Queued;
                self.set_dialog(Some(Dialog::StopJob { id: id.to_string(), queued, note: None, selected: 0 }));
            }
            Some(_) => self.info("That job has ended: c clears the finished jobs"),
            None => {}
        }
    }

    /// `c`: forgets the finished jobs and deletes their files (the worker says which it could not).
    pub(crate) fn clear_finished(&mut self) {
        let finished: Vec<String> =
            self.jobs.jobs.iter().filter(|j| !j.state.is_active()).map(|j| j.id().to_string()).collect();
        if finished.is_empty() {
            self.info("No finished jobs to clear");
            return;
        }
        self.send_job(JobCmd::Clear(finished));
    }
}

/// Whether `dialog_key` takes this key for the dialog itself: its keys other than letters with any modifier, its
/// letters (and space) plain. Kept in step with `dialog_key`'s arms.
fn dialog_own_key(k: &KeyChord) -> bool {
    use KeyCode::*;
    match k.code {
        Esc | Enter | Tab | BackTab | Right | Left | Down | Up | PageDown | PageUp | End => true,
        Char(c) => k.mods.is_empty() && "nyalhjk G".contains(c),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::{Freshness, ShowState, WorkerMsg};
    use crate::config::Config;
    use crate::keys::Keymap;
    use crate::model::{Label, Show, parse_show};
    use crate::theme::{Mode, Theme};
    use crossterm::event::KeyModifiers;
    use std::time::{Duration, Instant};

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

    /// Feeds the app the jobs worker's messages until `done`, for at most 10 s.
    fn pump(app: &mut App, rx: &std::sync::mpsc::Receiver<Event>, done: impl Fn(&App) -> bool) {
        let until = Instant::now() + Duration::from_secs(10);
        while !done(app) {
            assert!(Instant::now() < until, "timed out");
            if let Ok(Event::Worker(msg)) = rx.recv_timeout(Duration::from_millis(20)) {
                app.on_worker(msg);
            }
        }
    }

    /// A posted round refreshes the detail even if the list is still refreshing. Its toast waits for the list read
    /// after the round ended; that refresh does not take the already visible round away.
    #[test]
    fn a_posted_round_updates_the_detail_before_its_toast() {
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-jobs-app-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = crate::launcher::Store::open(dir.clone()).unwrap();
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
            source_preview: None,
            started_at: 1,
            pid: dead.id(),
            pgid: dead.id(),
            proc_start: None,
            stop_requested: false,
            notified: false,
            external: false,
            has_preview: false,
        };
        store.save(&record).unwrap();
        std::fs::write(store.file("1-1-1", "exit"), "0\n").unwrap();
        let mut app = app();
        let after_post = app.status.clone().unwrap();
        let mut before_post = after_post.clone();
        before_post.prs[0].rounds.clear();
        before_post.prs[0].label = Label::New;
        app.set_status(before_post.clone());
        let key = record.pr.clone();
        app.set_show(&key, Ok(Show { key: key.clone(), ..Show::default() }));
        app.start();
        // The refresh running began before the job ended.
        app.refresh_started_at = 0;
        let (tx, rx) = std::sync::mpsc::channel();
        app.enable_jobs(dir.clone(), vec!["gh".into()], tx);
        pump(&mut app, &rx, |a| !a.awaiting.is_empty());
        assert_eq!(app.jobs.jobs[0].state, JobState::Done);
        assert!(app.toasts.is_empty());
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Updating))));
        app.tick(Instant::now() + Duration::from_secs(1));
        let Some(Effect::LoadShow(req)) = app.effects.last() else { panic!("no detail read") };
        assert_eq!(req.key, key);
        let show = parse_show(
            r#"{"schema":1,"key":"github.com/o/r#1",
            "rounds":[{"round":1,"approach":"sound","counts":{"open_blocking":3}}],
            "decision":{"label":"early","flags":["too-big"],"decision":"nothing-new",
            "next_round":2,"reason":"no new commits since round 1"}}"#,
        )
        .unwrap();
        app.on_worker(WorkerMsg::Show { id: req.id, key, result: Ok(show) });
        assert_eq!(app.round_numbers(), [1]);
        assert!(app.selected_pr().unwrap().rounds.is_empty());
        assert!(app.refreshing && app.toasts.is_empty());

        // The default Overview sees the posted round and decision too, while the list still has neither.
        let mut term = ratatui::Terminal::new(ratatui::backend::TestBackend::new(160, 45)).unwrap();
        term.draw(|f| crate::ui::draw(f, &mut app)).unwrap();
        let overview = term
            .backend()
            .buffer()
            .content()
            .chunks(160)
            .map(|row| row.iter().skip(82).map(|cell| cell.symbol()).collect::<String>())
            .collect::<Vec<_>>()
            .join("\n");
        assert!(overview.contains("Early · 1 round · blocking 3"), "{overview}");
        assert!(overview.contains("Approach  Sound") && overview.contains("too-big"), "{overview}");
        assert!(overview.contains("nothing-new before round 2: no new commits since round 1"), "{overview}");

        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(before_post) });
        assert_eq!(app.round_numbers(), [1]);
        assert!(app.toasts.is_empty(), "that status was read before the round ended");
        assert!(app.refreshing && app.effects.last() == Some(&Effect::Refresh));
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(after_post) });
        assert_eq!(app.toasts.len(), 1);
        assert_eq!(app.toasts[0].toast.text, "Round 1 posted · #1 · blocking 3 · early");
        let until = Instant::now() + Duration::from_secs(5);
        while !store.records()[0].notified {
            assert!(Instant::now() < until, "not marked shown");
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn only_a_successful_round_on_this_pr_invalidates_its_detail() {
        let key = "github.com/o/r#1";
        for (pr, kind, state) in [
            (key, JobKind::Preview, JobState::Done),
            (key, JobKind::Round, JobState::NothingNew),
            ("github.com/o/r#2", JobKind::Round, JobState::Done),
        ] {
            let mut app = app();
            app.set_show(key, Ok(Show { key: key.into(), ..Show::default() }));
            let job = Job {
                record: JobRecord {
                    id: "1-1-1".into(),
                    kind,
                    pr: pr.into(),
                    url: String::new(),
                    account: None,
                    login: None,
                    argv: vec![],
                    source_preview: None,
                    started_at: 1,
                    pid: 1,
                    pgid: 1,
                    proc_start: None,
                    stop_requested: false,
                    notified: false,
                    external: false,
                    has_preview: false,
                },
                state,
                ended_at: Some(2),
                last_line: None,
            };
            app.on_worker(WorkerMsg::Jobs(JobsMsg::Jobs(vec![job])));
            app.on_worker(WorkerMsg::Jobs(JobsMsg::Ended(vec!["1-1-1".into()])));
            assert!(app.refreshing);
            assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh))));
        }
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
        // The shepherd: no -y, no --no-post, no --force-round; the account and the model.
        assert_eq!(
            job_argv(&cli, url, Some("me"), Some("m/x"), JobKind::Shepherd, true).join(" "),
            "gh pr-review shepherd --pr https://github.com/o/r/pull/1 -u me --model m/x"
        );
        let argv = vec!["/opt/my tools/gh-pr-review".to_string(), "it's".to_string(), "-y".to_string()];
        assert_eq!(shell_line(&argv), r#"'/opt/my tools/gh-pr-review' 'it'\''s' -y"#);
    }
}
