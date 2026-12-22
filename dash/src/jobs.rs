//! Jobs: `gh pr-review` runs (a round, a preview) that the dashboard starts in the background.
//!
//! A job is one command. The launcher (`launcher.rs`) starts it in a session of its own and keeps three files in
//! `<state>/jobs/`: `<id>.json` (the record below), `<id>.log` (stdout and stderr) and `<id>.exit` (the exit code,
//! written when the command ends). This module is pure: the record, the state the files give, the queue and the
//! toast a job's end shows.

use crate::model::{Blocking, Label, LoopDecision, Pr, PrRef, parse_time};
use serde::{Deserialize, Serialize};

/// What `<PR> --check --json` answered: its exit code (0 run, 3 stop, 5 no new commits, 8 not mergeable), the decision
/// (with the merge check's answer), and the account
/// it ran as, which the job then runs as.
#[derive(Debug, Clone)]
pub struct CheckAnswer {
    pub code: i32,
    pub decision: LoopDecision,
    /// Who the job runs as on `host`, the PR's: the `-u` login the check ran with, and the job runs with.
    pub login: String,
    pub host: String,
}

/// The CLI's local snapshot: only this revision can be posted after confirmation.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct SavedPreview {
    pub account: String,
    pub decision: String,
    pub head: String,
    pub body: String,
    pub revision: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum JobKind {
    /// `gh pr-review <PR> -y`: runs a round and posts it.
    Round,
    /// `gh pr-review <PR> -y --no-post`: runs a round and prints it.
    Preview,
    /// Posts a confirmed saved preview without generating a new review.
    Publish,
    /// `gh pr-review shepherd --pr <PR> -u <login>`: drafts the PR's next move, posts nothing.
    Shepherd,
    /// `gh pr-review notice <PR> -u <login> -y --revision <revision>`: posts the merge check's notice, as shown.
    Notice,
}

impl JobKind {
    pub fn name(self) -> &'static str {
        match self {
            JobKind::Round => "round",
            JobKind::Preview => "preview",
            JobKind::Publish => "publish",
            JobKind::Shepherd => "shepherd",
            JobKind::Notice => "notice",
        }
    }
}

/// `<id>.json`: what was started, and as whom. Written when the job starts; rewritten (atomically) when a stop is asked
/// for and when its end has been shown.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JobRecord {
    pub id: String,
    pub kind: JobKind,
    /// The PR key, `host/owner/repo#N`.
    pub pr: String,
    pub url: String,
    /// The `-u` login (a job always has one; `None` in an older record: the active account).
    pub account: Option<String>,
    /// The exact command, program first.
    pub argv: Vec<String>,
    /// For a publish job: the preview job it posts, kept so restored jobs know what has already been posted.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_preview: Option<String>,
    /// Unix seconds: when it started (when it was queued, until then).
    pub started_at: i64,
    /// The wrapper's PID: the leader of the job's session and process group (0 while queued).
    pub pid: u32,
    pub pgid: u32,
    /// When the wrapper's process started, as `ps -o lstart` gives it (`launcher::identify`): with the PID and the
    /// group, what tells the wrapper from a later process that has its PID. `None` while queued.
    #[serde(default)]
    pub proc_start: Option<String>,
    /// The account the job runs as (on the PR's host), as the loop check named it: the `-u` login.
    #[serde(default)]
    pub login: Option<String>,
    /// `K` asked for it to stop: an end without a usual exit code is that stop, not a failure.
    #[serde(default)]
    pub stop_requested: bool,
    /// Its end has been shown (a toast): a later start does not show it again.
    #[serde(default)]
    pub notified: bool,
    /// Started outside the dashboard (a direct CLI run, not through `launcher::launch`).
    #[serde(default, skip_serializing_if = "is_false")]
    pub external: bool,
    /// Whether this preview job saved a publishable `preview.json` snapshot under its `id`.
    #[serde(default, skip_serializing_if = "is_false")]
    pub has_preview: bool,
}

fn is_false(b: &bool) -> bool {
    !*b
}

/// Where a job is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JobState {
    Queued,
    Running,
    /// Exit 0.
    Done,
    /// Exit 3: the loop check stopped the round.
    LoopStop,
    /// Exit 5: no new commits since the last round.
    NothingNew,
    /// Exit 8: GitHub can't merge the PR as it is (conflicts, behind its base, closed, …): no review ran, and a round
    /// told the author in a PR comment.
    NotMergeable,
    /// Any other exit code (1 error, 4 checkout changed or unreadable, 6 rounds changed while it ran, …); `None` when
    /// the exit file can't be read as a number.
    Failed(Option<i32>),
    /// Stopped with `K`.
    Stopped,
    /// Its process is gone and it left no exit code: killed with its wrapper, or the machine restarted.
    Lost,
}

impl JobState {
    /// The state the files give: the `.exit` file's text when there is one, whether the job's process is alive, and
    /// whether a stop was asked for.
    pub fn from_files(exit: Option<&str>, alive: bool, stop_requested: bool) -> JobState {
        match exit {
            Some(text) => match text.trim().parse::<i32>().ok() {
                Some(0) => JobState::Done,
                Some(3) => JobState::LoopStop,
                Some(5) => JobState::NothingNew,
                Some(8) => JobState::NotMergeable,
                _ if stop_requested => JobState::Stopped,
                code => JobState::Failed(code),
            },
            None if alive => JobState::Running,
            None if stop_requested => JobState::Stopped,
            None => JobState::Lost,
        }
    }

    pub fn is_active(self) -> bool {
        matches!(self, JobState::Queued | JobState::Running)
    }

    pub fn title(self) -> String {
        match self {
            JobState::Queued => "queued".into(),
            JobState::Running => "running".into(),
            JobState::Done => "done".into(),
            JobState::LoopStop => "stopped by the loop check".into(),
            JobState::NothingNew => "nothing to review".into(),
            JobState::NotMergeable => "not mergeable".into(),
            JobState::Failed(Some(6)) => "failed: rounds changed".into(),
            JobState::Failed(Some(code)) => format!("failed (exit {code})"),
            JobState::Failed(None) => "failed".into(),
            JobState::Stopped => "stopped".into(),
            JobState::Lost => "lost".into(),
        }
    }
}

/// A job as the dashboard knows it: its record and what the files said last.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Job {
    pub record: JobRecord,
    pub state: JobState,
    /// Unix seconds (the `.exit` file's time, or when it was seen gone).
    pub ended_at: Option<i64>,
    /// The log's last line, while it runs.
    pub last_line: Option<String>,
}

impl Job {
    pub fn has_saved_preview(&self) -> bool {
        self.state == JobState::Done
            && self.record.kind == JobKind::Preview
            && (self.record.has_preview
                || matches!(self.record.argv.as_slice(), [.., flag, id] if flag == "--preview-id" && id == self.id()))
    }

    pub fn queued(record: JobRecord) -> Job {
        Job { record, state: JobState::Queued, ended_at: None, last_line: None }
    }

    pub fn id(&self) -> &str {
        &self.record.id
    }

    /// Seconds it ran (or has been running, or waiting), at `now`.
    pub fn duration(&self, now: i64) -> i64 {
        (self.ended_at.unwrap_or(now) - self.record.started_at).max(0)
    }
}

/// The jobs of this dashboard: the ones started here and the ones found in the jobs folder at start.
#[derive(Debug, Clone, Default)]
pub struct JobList {
    /// In the order they were queued.
    pub jobs: Vec<Job>,
}

impl JobList {
    pub fn get(&self, id: &str) -> Option<&Job> {
        self.jobs.iter().find(|j| j.id() == id)
    }

    pub fn get_mut(&mut self, id: &str) -> Option<&mut Job> {
        self.jobs.iter_mut().find(|j| j.id() == id)
    }

    pub fn preview_published(&self, preview: &Job) -> bool {
        self.jobs.iter().any(|j| {
            j.state == JobState::Done
                && j.record.kind == JobKind::Publish
                && j.record.pr.eq_ignore_ascii_case(&preview.record.pr)
                && j.record.source_preview.as_deref() == Some(preview.id())
        })
    }

    /// The PR's job that is queued or running: one at a time per PR.
    pub fn active_for(&self, key: &str) -> Option<&Job> {
        self.jobs.iter().find(|j| j.record.pr.eq_ignore_ascii_case(key) && j.state.is_active())
    }

    pub fn running(&self) -> usize {
        self.jobs.iter().filter(|j| j.state == JobState::Running).count()
    }

    pub fn queued(&self) -> usize {
        self.jobs.iter().filter(|j| j.state == JobState::Queued).count()
    }

    /// Queues a job; refused while the PR has one queued or running.
    pub fn enqueue(&mut self, record: JobRecord) -> Result<(), String> {
        if let Some(j) = self.active_for(&record.pr) {
            return Err(format!(
                "{} already has a {} {}",
                PrRef::parse(&record.pr).short(),
                j.record.kind.name(),
                j.state.title()
            ));
        }
        self.jobs.push(Job::queued(record));
        Ok(())
    }

    /// The queued job to start now, first in first out, while fewer than `max` run.
    pub fn next_to_start(&self, max: usize) -> Option<&Job> {
        if self.running() >= max.max(1) {
            return None;
        }
        self.jobs.iter().find(|j| j.state == JobState::Queued)
    }

    /// The order of the Jobs view: running (oldest first), queued (next first), then finished (latest first).
    pub fn view_order(&self) -> Vec<usize> {
        let of = |s: fn(&JobState) -> bool| (0..self.jobs.len()).filter(move |i| s(&self.jobs[*i].state));
        let mut finished: Vec<usize> = of(|s| !s.is_active()).collect();
        finished.sort_by_key(|i| std::cmp::Reverse(self.jobs[*i].ended_at.unwrap_or(self.jobs[*i].record.started_at)));
        of(|s| *s == JobState::Running).chain(of(|s| *s == JobState::Queued)).chain(finished).collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level {
    Good,
    Warn,
    Bad,
}

/// What a job's end says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Toast {
    pub text: String,
    pub level: Level,
}

/// Whether a job's end toast needs the status read after it ended: a posted round's numbers come from there.
pub fn toast_needs_refresh(job: &Job) -> bool {
    job.state == JobState::Done && matches!(job.record.kind, JobKind::Round | JobKind::Publish)
}

/// How far GitHub's clock (a round's posting time) may be ahead of this machine's (the job's end).
const CLOCK_SKEW: i64 = 60;

/// The round a job posted: the PR's one round posted while the job ran (from its start to its end, give or take the
/// clocks), as an index into `pr.rounds`. `None` when no round, or more than one, was posted then: another reviewer's
/// round can come after the job's, before the status is read.
pub fn posted_round(job: &Job, pr: &Pr) -> Option<usize> {
    let ended = job.ended_at?;
    let during = |at: i64| at >= job.record.started_at && at <= ended + CLOCK_SKEW;
    let mut hits =
        pr.rounds.iter().enumerate().filter(|(_, r)| r.at.as_deref().and_then(parse_time).is_some_and(during));
    match (hits.next(), hits.next()) {
        (Some((i, _)), None) => Some(i),
        _ => None,
    }
}

/// The toast for a job that ended, with the PR as the status lists it (for a posted round: the status read after it).
pub fn toast(job: &Job, pr: Option<&Pr>) -> Toast {
    let number = format!("#{}", PrRef::parse(&job.record.pr).number);
    let label = pr.map(|p| p.label).filter(|l| *l != Label::Other).map(|l| l.name().to_lowercase());
    let last_round = pr.and_then(|p| p.rounds.last());
    let (text, level) = match (job.state, job.record.kind) {
        (JobState::Done, JobKind::Round | JobKind::Publish) => {
            // Its numbers only when the round it posted is known; the PR's label then too.
            let Some((pr, i)) = pr.and_then(|p| Some((p, posted_round(job, p)?))) else {
                return Toast { text: format!("Round posted · {number}"), level: Level::Good };
            };
            let r = &pr.rounds[i];
            let count = |b: Blocking| match b {
                Blocking::Count(n) => Some(n.to_string()),
                Blocking::Unknown => Some("?".into()),
                Blocking::NoReview => None,
            };
            let mut parts = vec![format!("Round {} posted", r.round), number];
            let was = i.checked_sub(1).and_then(|i| count(pr.rounds[i].blocking_value()));
            match (count(r.blocking_value()), was) {
                (Some(now), Some(was)) => parts.push(format!("blocking {now} (was {was})")),
                (Some(now), None) => parts.push(format!("blocking {now}")),
                (None, _) => parts.push("no code review".into()),
            }
            parts.extend(label);
            (parts.join(" · "), Level::Good)
        }
        (JobState::Done, JobKind::Preview) => {
            let hint = if job.has_saved_preview() { "open Jobs to read or post" } else { "see the log" };
            (format!("Preview of {number} done · {hint}"), Level::Good)
        }
        (JobState::Done, JobKind::Notice) => (format!("Notice on {number}: the author is told"), Level::Good),
        // Its drafts are in the inbox read after it (`shepherd_toast`); without them, the log says.
        (JobState::Done, JobKind::Shepherd) => (format!("Shepherd {number} done · see the log"), Level::Good),
        (JobState::LoopStop, _) => {
            let label = label.map(|l| format!(" · {l}")).unwrap_or_default();
            (format!("Loop check stopped {number}{label} · see the diagnosis"), Level::Warn)
        }
        (JobState::NothingNew, _) => {
            let since = last_round.map_or("the last round".to_string(), |r| format!("round {}", r.round));
            (format!("{number} · no new commits since {since}"), Level::Warn)
        }
        (JobState::NotMergeable, _) => {
            (format!("{number} · can't be merged as it is, not reviewed · see the log"), Level::Warn)
        }
        (JobState::Failed(Some(7)), JobKind::Notice) => {
            (format!("{number} · the notice changed since it was shown · nothing posted"), Level::Warn)
        }
        (JobState::Failed(_), JobKind::Notice) => {
            (format!("Posting the notice on {number} failed · see the log"), Level::Bad)
        }
        (JobState::Failed(Some(6)), _) => {
            (format!("{number} · the rounds changed while it ran · see the log"), Level::Bad)
        }
        (JobState::Failed(_), JobKind::Publish) => {
            (format!("Posting the preview of {number} failed · see the log"), Level::Bad)
        }
        (JobState::Failed(_), JobKind::Round) => (format!("Review of {number} failed · see the log"), Level::Bad),
        (JobState::Failed(_), JobKind::Preview) => (format!("Preview of {number} failed · see the log"), Level::Bad),
        (JobState::Failed(_), JobKind::Shepherd) => (format!("Shepherd {number} failed · see the log"), Level::Bad),
        (JobState::Stopped, kind) => (format!("Stopped the {} of {number}", kind.name()), Level::Warn),
        (JobState::Lost, kind) => {
            (format!("Lost the {} of {number}: it ended without an exit code · see the log", kind.name()), Level::Bad)
        }
        (JobState::Queued | JobState::Running, kind) => (format!("The {} of {number} runs", kind.name()), Level::Warn),
    };
    Toast { text, level }
}

/// A shepherd job's end, with the PR's pending drafts as the inbox read after it lists them, but the ones `before` it
/// (the drafts the dashboard knew when it started the job): the ones made while it ran, by this machine's clock, from
/// its start to its end. `Shepherd #813: 1 draft · comment.loop-check`, or nothing to do (the PR needs no move, is
/// unchanged since its last proposal, or its draft was `none`, applied at once).
pub fn shepherd_toast(job: &Job, drafts: &[&crate::model::Proposal], before: &[String]) -> Toast {
    let number = format!("#{}", PrRef::parse(&job.record.pr).number);
    let ended = job.ended_at.unwrap_or(i64::MAX - 1);
    let made: Vec<&str> = drafts
        .iter()
        .filter(|p| !before.contains(&p.id))
        .filter(|p| {
            p.created_at
                .as_deref()
                .and_then(parse_time)
                .is_some_and(|at| at >= job.record.started_at && at <= ended + 1)
        })
        .map(|p| p.action.as_str())
        .collect();
    let text = match made.len() {
        0 => format!("Shepherd {number}: nothing to do"),
        1 => format!("Shepherd {number}: 1 draft · {}", made[0]),
        n => format!("Shepherd {number}: {n} drafts · {}", made.join(", ")),
    };
    Toast { text, level: Level::Good }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{parse_status, parse_time};

    fn record(id: &str, pr: &str, kind: JobKind) -> JobRecord {
        JobRecord {
            id: id.into(),
            kind,
            pr: pr.into(),
            url: String::new(),
            account: None,
            argv: vec!["gh".into(), "pr-review".into()],
            source_preview: None,
            started_at: 100,
            pid: 0,
            pgid: 0,
            proc_start: None,
            login: None,
            stop_requested: false,
            notified: false,
            external: false,
            has_preview: false,
        }
    }

    /// A shepherd job's toast: the drafts made while it ran (not one known before it, nor one older than its start),
    /// nothing to do, or its failure.
    #[test]
    fn shepherd_toasts() {
        use crate::model::parse_inbox;
        let mut job = Job::queued(record("s", "github.com/o/r#7", JobKind::Shepherd));
        job.record.started_at = parse_time("2026-11-26T09:00:00Z").unwrap();
        job.state = JobState::Done;
        job.ended_at = Some(job.record.started_at + 60);
        let inbox = parse_inbox(
            r#"{"schema":1,"proposals":[
              {"id":"new","key":"github.com/o/r#7","action":"comment.nudge","created_at":"2026-11-26T09:00:40Z"},
              {"id":"known","key":"github.com/o/r#7","action":"comment.nudge","created_at":"2026-11-26T09:00:00Z"},
              {"id":"old","key":"github.com/o/r#7","action":"comment.loop-check","created_at":"2026-11-25T09:00:00Z"}]}"#,
        )
        .unwrap();
        let drafts = inbox.for_pr("github.com/o/r#7");
        let toast = shepherd_toast(&job, &drafts, &["known".into()]);
        assert_eq!((toast.text.as_str(), toast.level), ("Shepherd #7: 1 draft · comment.nudge", Level::Good));
        assert_eq!(shepherd_toast(&job, &drafts, &[]).text, "Shepherd #7: 2 drafts · comment.nudge, comment.nudge");
        assert_eq!(shepherd_toast(&job, &drafts[2..], &[]).text, "Shepherd #7: nothing to do");
        job.state = JobState::Failed(Some(1));
        assert_eq!(toast_text(&job), "Shepherd #7 failed · see the log");
        job.state = JobState::Stopped;
        assert_eq!(toast_text(&job), "Stopped the shepherd of #7");
    }

    fn toast_text(job: &Job) -> String {
        toast(job, None).text
    }

    #[test]
    fn exit_files_give_the_state() {
        use JobState::*;
        let state = |exit: Option<&str>, alive, stop| JobState::from_files(exit, alive, stop);
        assert_eq!(state(Some("0\n"), false, false), Done);
        assert_eq!(state(Some("3\n"), false, false), LoopStop);
        assert_eq!(state(Some("5"), false, false), NothingNew);
        assert_eq!(state(Some("8"), false, false), NotMergeable);
        assert_eq!(state(Some("8"), false, true), NotMergeable, "it ended by itself before the stop");
        for code in [1, 4, 6, 127, 143] {
            assert_eq!(state(Some(&code.to_string()), false, false), Failed(Some(code)));
        }
        assert_eq!(state(Some("garbage"), false, false), Failed(None));
        // An exit file is the end, whether the wrapper is still around or not.
        assert_eq!(state(Some("0"), true, false), Done);
        assert_eq!(state(None, true, false), Running);
        assert_eq!(state(None, true, true), Running);
        // Gone without an exit file: lost, unless it was stopped.
        assert_eq!(state(None, false, false), Lost);
        assert_eq!(state(None, false, true), Stopped);
        assert_eq!(state(Some("143"), false, true), Stopped);
        // A job that ended on its own before the stop reached it keeps its end.
        assert_eq!(state(Some("0"), false, true), Done);
        assert_eq!(state(Some("3"), false, true), LoopStop);
    }

    #[test]
    fn one_job_per_pr_and_a_fifo_queue() {
        let mut list = JobList::default();
        list.enqueue(record("a", "h/o/r#1", JobKind::Round)).unwrap();
        let err = list.enqueue(record("b", "h/o/r#1", JobKind::Preview)).unwrap_err();
        assert_eq!(err, "r#1 already has a round queued");
        list.enqueue(record("c", "h/o/r#2", JobKind::Preview)).unwrap();
        list.enqueue(record("d", "h/o/r#3", JobKind::Round)).unwrap();
        assert_eq!(list.next_to_start(2).map(Job::id), Some("a"));
        list.get_mut("a").unwrap().state = JobState::Running;
        assert_eq!(
            list.enqueue(record("e", "h/o/r#1", JobKind::Round)).unwrap_err(),
            "r#1 already has a round running"
        );
        assert_eq!(list.next_to_start(2).map(Job::id), Some("c"));
        list.get_mut("c").unwrap().state = JobState::Running;
        // Two running, at most two: d waits.
        assert_eq!(list.next_to_start(2), None);
        assert_eq!((list.running(), list.queued()), (2, 1));
        list.get_mut("a").unwrap().state = JobState::Done;
        assert_eq!(list.next_to_start(2).map(Job::id), Some("d"));
        // Its job done, the PR takes another.
        list.enqueue(record("f", "h/o/r#1", JobKind::Round)).unwrap();
        list.get_mut("a").unwrap().ended_at = Some(200);
        assert_eq!(list.view_order().iter().map(|i| list.jobs[*i].id()).collect::<Vec<_>>(), ["c", "d", "f", "a"]);
    }

    fn pr(rounds: &str, label: &str) -> Pr {
        let text = format!(
            r#"{{"schema":1,"prs":[{{"key":"github.com/acme/widgets#823","label":"{label}","rounds":{rounds}}}]}}"#
        );
        parse_status(&text).unwrap().prs.remove(0)
    }

    /// A job that ran from 2026-11-26T10:00:00Z to 10:10:00Z.
    fn ended(kind: JobKind, state: JobState) -> Job {
        let mut r = record("x", "github.com/acme/widgets#823", kind);
        r.started_at = parse_time(T0).unwrap();
        Job { record: r, state, ended_at: Some(parse_time(T0).unwrap() + 600), last_line: None }
    }

    const T0: &str = "2026-11-26T10:00:00Z";

    #[test]
    fn toast_texts() {
        let two = pr(
            r#"[{"round":1,"blocking":6,"at":"2026-11-25T10:00:00Z"},{"round":2,"blocking":7,"at":"2026-11-25T12:00:00Z"},
            {"round":3,"blocking":5,"at":"2026-11-26T10:09:30Z"}]"#,
            "converging",
        );
        let text = |kind, state, pr: Option<&Pr>| toast(&ended(kind, state), pr).text;
        assert_eq!(
            text(JobKind::Round, JobState::Done, Some(&two)),
            "Round 3 posted · #823 · blocking 5 (was 7) · converging"
        );
        let one = pr(r#"[{"round":1,"blocking":null,"at":"2026-11-26T10:05:00Z"}]"#, "unknown");
        assert_eq!(text(JobKind::Round, JobState::Done, Some(&one)), "Round 1 posted · #823 · blocking ? · unknown");
        let rethink = pr(
            r#"[{"round":1,"blocking":2,"at":"2026-11-20T10:00:00Z"},{"round":2,"code_review":false,"at":"2026-11-26T10:10:30Z"}]"#,
            "early",
        );
        assert_eq!(
            text(JobKind::Round, JobState::Done, Some(&rethink)),
            "Round 2 posted · #823 · no code review · early"
        );
        assert_eq!(text(JobKind::Round, JobState::Done, None), "Round posted · #823");
        assert_eq!(text(JobKind::Preview, JobState::Done, Some(&two)), "Preview of #823 done · see the log");
        let churning = pr(r#"[{"round":1,"blocking":6},{"round":2,"blocking":7}]"#, "churning");
        assert_eq!(
            text(JobKind::Round, JobState::LoopStop, Some(&churning)),
            "Loop check stopped #823 · churning · see the diagnosis"
        );
        assert_eq!(text(JobKind::Round, JobState::NothingNew, Some(&churning)), "#823 · no new commits since round 2");
        assert_eq!(
            text(JobKind::Round, JobState::NotMergeable, Some(&churning)),
            "#823 · can't be merged as it is, not reviewed · see the log"
        );
        assert_eq!(JobState::NotMergeable.title(), "not mergeable");
        assert_eq!(text(JobKind::Notice, JobState::Done, None), "Notice on #823: the author is told");
        assert_eq!(
            text(JobKind::Notice, JobState::Failed(Some(7)), None),
            "#823 · the notice changed since it was shown · nothing posted"
        );
        assert_eq!(
            text(JobKind::Notice, JobState::Failed(Some(1)), None),
            "Posting the notice on #823 failed · see the log"
        );
        assert!(!toast_needs_refresh(&ended(JobKind::Notice, JobState::Done)), "a notice posts no round");
        for code in [Some(1), Some(4), None] {
            assert_eq!(text(JobKind::Round, JobState::Failed(code), None), "Review of #823 failed · see the log");
        }
        assert_eq!(text(JobKind::Preview, JobState::Failed(Some(1)), None), "Preview of #823 failed · see the log");
        assert_eq!(
            text(JobKind::Round, JobState::Failed(Some(6)), None),
            "#823 · the rounds changed while it ran · see the log"
        );
        assert_eq!(text(JobKind::Round, JobState::Stopped, None), "Stopped the round of #823");
        assert!(text(JobKind::Preview, JobState::Lost, None).starts_with("Lost the preview of #823"));
        assert!(toast_needs_refresh(&ended(JobKind::Round, JobState::Done)));
        assert!(!toast_needs_refresh(&ended(JobKind::Preview, JobState::Done)));
        assert!(!toast_needs_refresh(&ended(JobKind::Round, JobState::LoopStop)));
    }

    /// The toast's numbers are the job's round's: the one posted while it ran. Another round posted after it (before
    /// the status was read), none in its time, or two: the generic text, without numbers nor label.
    #[test]
    fn a_rounds_toast_names_the_round_the_job_posted() {
        let job = ended(JobKind::Round, JobState::Done);
        let text = |rounds: &str| toast(&job, Some(&pr(rounds, "converging"))).text;
        // Round 3 is the job's; round 4, posted an hour after it ended, is someone else's.
        let later = r#"[{"round":2,"blocking":7,"at":"2026-11-25T12:00:00Z"},{"round":3,"blocking":5,"at":"2026-11-26T10:08:00Z"},
            {"round":4,"blocking":1,"at":"2026-11-26T11:10:00Z"}]"#;
        assert_eq!(text(later), "Round 3 posted · #823 · blocking 5 (was 7) · converging");
        // Only a later round: which round the job posted is not known.
        let only_later = r#"[{"round":2,"blocking":7,"at":"2026-11-25T12:00:00Z"},{"round":3,"blocking":1,"at":"2026-11-26T11:10:00Z"}]"#;
        assert_eq!(text(only_later), "Round posted · #823");
        // Two rounds while it ran: not known either.
        let two = r#"[{"round":3,"blocking":5,"at":"2026-11-26T10:02:00Z"},{"round":4,"blocking":1,"at":"2026-11-26T10:08:00Z"}]"#;
        assert_eq!(text(two), "Round posted · #823");
        // Rounds without a time (an older CLI): not known.
        assert_eq!(text(r#"[{"round":1,"blocking":2}]"#), "Round posted · #823");
        // Up to a minute after its end counts: GitHub's clock may be ahead.
        let late = r#"[{"round":1,"blocking":2,"at":"2026-11-26T10:10:59Z"}]"#;
        assert_eq!(text(late), "Round 1 posted · #823 · blocking 2 · converging");
        let before = r#"[{"round":1,"blocking":2,"at":"2026-11-26T09:59:59Z"}]"#;
        assert_eq!(text(before), "Round posted · #823");
    }

    #[test]
    fn the_record_reads_back() {
        let mut r = record("1764140000000-42-1", "github.com/o/r#1", JobKind::Preview);
        r.account = Some("me".into());
        let json = serde_json::to_string(&r).unwrap();
        assert!(json.contains(r#""kind":"preview""#), "{json}");
        assert_eq!(serde_json::from_str::<JobRecord>(&json).unwrap(), r);
        // A record without the later fields reads too.
        let old = json.replace(r#","proc_start":null,"login":null,"stop_requested":false,"notified":false"#, "");
        assert_eq!(serde_json::from_str::<JobRecord>(&old).unwrap(), r);
        assert!(!json.contains("external") && !json.contains("has_preview"), "false defaults omitted: {json}");
        r.external = true;
        r.has_preview = true;
        let ext_json = serde_json::to_string(&r).unwrap();
        assert_eq!(serde_json::from_str::<JobRecord>(&ext_json).unwrap(), r);
    }

    #[test]
    fn external_preview_and_case_insensitive_pr_matching() {
        let mut r = record("1764140000-42-1", "github.com/O/R#1", JobKind::Preview);
        r.external = true;
        r.has_preview = true;
        let preview = Job { record: r, state: JobState::Done, ended_at: Some(200), last_line: None };
        assert!(preview.has_saved_preview());

        let mut running = record("1764140000-42-2", "github.com/O/R#2", JobKind::Round);
        running.external = true;
        let mut list = JobList::default();
        list.jobs.push(preview.clone());
        list.jobs.push(Job { record: running, state: JobState::Running, ended_at: None, last_line: None });
        assert!(list.active_for("github.com/o/r#2").is_some());

        let mut pub_rec = record("1764140000-42-3", "github.com/o/r#1", JobKind::Publish);
        pub_rec.source_preview = Some(preview.id().into());
        list.jobs.push(Job { record: pub_rec, state: JobState::Done, ended_at: Some(250), last_line: None });
        assert!(list.preview_published(&preview));
    }
}
