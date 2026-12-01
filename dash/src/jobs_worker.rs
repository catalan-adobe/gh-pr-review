//! The jobs worker: the thread that owns the jobs folder and the jobs' processes.
//!
//! Every file and process call for jobs is made here, not on the UI thread: reading and saving records, the folder's
//! lock, starting a job (`launcher::launch`), reaping it, reading its exit file and its log, verifying a job's process
//! before a signal, stopping it. A slow disk (a network home folder, a stalled mount) slows the jobs, not the keys and
//! the drawing. The app sends `JobCmd`s; the worker answers with `JobsMsg`s on the event channel, as the other workers
//! do: the list of jobs after each change, the ends, the open log.
//!
//! Stops: `K` verifies the job's process (`launcher::signal_job`) and sends SIGTERM to its group; the worker then waits
//! for the wrapper's exit file, and sends SIGKILL to what is left of the group once it is there or after `GRACE`. A job
//! the dashboard started keeps its child unreaped until then, so that its PID can't name another process. A quit
//! (`Shutdown`) finishes the stops under way (at most `GRACE` in all) and leaves the other running jobs alone. A record
//! that asks for a stop, found at start with its process still there, has its stop resumed.

use crate::Event;
use crate::app::WorkerMsg;
use crate::jobs::{Job, JobList, JobRecord, JobState};
use crate::launcher::{self, Identity, Store};
use crate::model::PrRef;
use crate::sys::{SIGKILL, SIGTERM};
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Child;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// How often the worker reads the running jobs' files.
const POLL: Duration = Duration::from_millis(200);
/// How often a job this dashboard did not start (found at start) has its process verified, and queued jobs try to
/// start while other dashboards' jobs fill the limit.
const SLOW_POLL: Duration = Duration::from_secs(1);
/// SIGTERM to SIGKILL; and how long a quit waits for the stops under way, in all.
pub const GRACE: Duration = Duration::from_secs(5);
/// How much of a log the log view reads: its end.
const LOG_BYTES: u64 = 512 * 1024;

fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

/// What the app asks of the worker.
#[derive(Debug)]
pub enum JobCmd {
    /// Queue a job (its record: what to run, as whom), and start it when the limit allows: answered by `Admitted`.
    Enqueue(JobRecord),
    /// Take a queued job off the queue: answered by `Unqueued`, or `NotQueued` when it started (or ended) meanwhile.
    Unqueue(String),
    /// Stop a running job: answered by `Stopping` or `StopRefused`.
    Stop(String),
    /// The job's end has been shown: its record says so.
    Notified(String),
    /// Forget these finished jobs and delete their files: answered by `Cleared`.
    Clear(Vec<String>),
    /// Follow this job's log (`None`: no log is open): `Log` brings it, and again when it grows.
    WatchLog(Option<String>),
    /// The dashboard quits: finish the stops under way, then answer on the channel.
    Shutdown(Sender<()>),
}

/// How an `Enqueue` went.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admission {
    Running,
    /// Waiting: this many jobs run, in all the dashboards that share the jobs folder.
    Queued(usize),
    /// Refused, with why; empty when it could not start (a `Warn` said why).
    Refused(String),
}

/// What the worker tells the app.
#[derive(Debug, Clone)]
pub enum JobsMsg {
    /// The jobs now, in the order they were queued: after every change.
    Jobs(Vec<Job>),
    /// These jobs ended (each is told once): after the `Jobs` that has their end.
    Ended(Vec<String>),
    Admitted {
        id: String,
        admission: Admission,
    },
    Unqueued {
        id: String,
    },
    /// The job was not queued any more: it started, or ended.
    NotQueued {
        id: String,
        state: Option<JobState>,
    },
    Stopping {
        id: String,
    },
    StopRefused {
        id: String,
        why: String,
    },
    Cleared {
        cleared: Vec<String>,
        /// (job ID, why).
        failed: Vec<(String, String)>,
    },
    /// The open log's end, cleaned for the screen, and its size.
    Log {
        id: String,
        lines: Vec<String>,
        size: u64,
    },
    Warn(String),
}

/// The app's end of the worker.
#[derive(Debug)]
pub struct JobsHandle {
    tx: Sender<JobCmd>,
}

impl JobsHandle {
    /// Starts the worker on the jobs folder `dir` (made if missing), with at most `max_jobs` running; it answers on
    /// `events`.
    pub fn spawn(dir: PathBuf, max_jobs: usize, events: Sender<Event>) -> JobsHandle {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || Worker::new(dir, max_jobs, events, rx).run());
        JobsHandle { tx }
    }

    pub fn send(&self, cmd: JobCmd) {
        let _ = self.tx.send(cmd);
    }

    /// Finishes the stops under way (at most `GRACE`) and stops the worker; true when it answered in `timeout`.
    pub fn shutdown(&self, timeout: Duration) -> bool {
        let (tx, rx) = mpsc::channel();
        if self.tx.send(JobCmd::Shutdown(tx)).is_err() {
            return true;
        }
        rx.recv_timeout(timeout).is_ok()
    }
}

/// A stop under way: SIGTERM went at `since`.
#[derive(Debug, Clone, Copy)]
struct PendingStop {
    since: Instant,
}

struct Worker {
    dir: PathBuf,
    max: usize,
    events: Sender<Event>,
    rx: Receiver<JobCmd>,
    store: Option<Store>,
    jobs: JobList,
    /// The jobs started here: reaped when they end, but not while a stop is under way.
    children: HashMap<String, Child>,
    stops: HashMap<String, PendingStop>,
    /// When a job found at start last had its process verified, and whether it was its wrapper still.
    verified: HashMap<String, (Instant, bool)>,
    /// The log open in the app, and its size when last sent.
    log: Option<(String, Option<u64>)>,
    last_admit: Option<Instant>,
    changed: bool,
}

impl Worker {
    fn new(dir: PathBuf, max: usize, events: Sender<Event>, rx: Receiver<JobCmd>) -> Worker {
        Worker {
            dir,
            max: max.max(1),
            events,
            rx,
            store: None,
            jobs: JobList::default(),
            children: HashMap::new(),
            stops: HashMap::new(),
            verified: HashMap::new(),
            log: None,
            last_admit: None,
            changed: false,
        }
    }

    fn send(&self, msg: JobsMsg) {
        let _ = self.events.send(Event::Worker(WorkerMsg::Jobs(msg)));
    }

    fn run(mut self) {
        match Store::open(self.dir.clone()) {
            Ok(store) => self.store = Some(store),
            Err(e) => {
                let dir = self.dir.display().to_string();
                self.send(JobsMsg::Warn(format!("No jobs: the jobs folder {dir} can't be made: {e}")));
                // Nothing to do; a quit still gets its answer.
                while let Ok(cmd) = self.rx.recv() {
                    if let JobCmd::Shutdown(reply) = cmd {
                        let _ = reply.send(());
                        return;
                    }
                }
                return;
            }
        }
        self.restore();
        let mut next_poll = Instant::now() + POLL;
        loop {
            match self.rx.recv_timeout(next_poll.saturating_duration_since(Instant::now())) {
                Ok(JobCmd::Shutdown(reply)) => {
                    self.shutdown();
                    let _ = reply.send(());
                    return;
                }
                Ok(cmd) => self.command(cmd),
                Err(RecvTimeoutError::Timeout) => {}
                // The app is gone without a quit (a test that drops it): the stops under way still finish.
                Err(RecvTimeoutError::Disconnected) => {
                    self.shutdown();
                    return;
                }
            }
            if Instant::now() >= next_poll {
                self.poll();
                next_poll = Instant::now() + POLL;
            }
            self.publish();
        }
    }

    fn store(&self) -> &Store {
        self.store.as_ref().expect("the store is open while the worker runs")
    }

    /// Sends the jobs when they changed.
    fn publish(&mut self) {
        if self.changed {
            self.changed = false;
            self.send(JobsMsg::Jobs(self.jobs.jobs.clone()));
        }
    }

    // ── start ───────────────────────────────────────────────────────────────

    /// Reads the records in the folder: the jobs started before (here or by another dashboard). Each one's state comes
    /// from its files and its process; a stop asked for, whose process is still there, goes on.
    fn restore(&mut self) {
        for record in self.store().records() {
            self.jobs.jobs.push(Job { record, state: JobState::Running, ended_at: None, last_line: None });
        }
        self.changed = true;
        for job in &self.jobs.jobs {
            if !job.record.stop_requested || self.store().exit(job.id()).is_some() {
                continue;
            }
            // Asked to stop, and running still: SIGTERM again (its process verified), SIGKILL after the grace.
            if launcher::signal_job(&job.record, SIGTERM).is_ok() {
                self.stops.insert(job.id().to_string(), PendingStop { since: Instant::now() });
            }
        }
        self.poll();
        self.publish();
    }

    // ── the poll ────────────────────────────────────────────────────────────

    /// Whether the running job's wrapper is still there: its child, for a job started here (reaped once it ended, not
    /// while a stop is under way); its verified process, for one found at start.
    fn alive(&mut self, id: &str, record: &JobRecord) -> bool {
        if let Some(child) = self.children.get_mut(id) {
            if self.stops.contains_key(id) {
                return true;
            }
            return match child.try_wait() {
                Ok(None) => true,
                _ => {
                    self.children.remove(id);
                    false
                }
            };
        }
        let now = Instant::now();
        if let Some((at, alive)) = self.verified.get(id)
            && now.duration_since(*at) < SLOW_POLL
        {
            return *alive;
        }
        let alive = live(record);
        self.verified.insert(id.to_string(), (now, alive));
        alive
    }

    /// Reads the running jobs' files: ends, last log lines; moves the stops on; starts queued jobs; reads the open log
    /// again when it grew.
    fn poll(&mut self) {
        let running: Vec<(String, JobRecord)> = self
            .jobs
            .jobs
            .iter()
            .filter(|j| j.state == JobState::Running)
            .map(|j| (j.id().to_string(), j.record.clone()))
            .collect();
        let mut ended = Vec::new();
        for (id, record) in running {
            let alive = self.alive(&id, &record);
            // The exit file is read after the liveness check: the wrapper writes it just before it exits.
            let exit = self.store().exit(&id);
            let state = JobState::from_files(exit.as_ref().map(|(t, _)| t.as_str()), alive, record.stop_requested);
            let last_line = if state == JobState::Running { self.store().last_line(&id) } else { None };
            let Some(job) = self.jobs.get_mut(&id) else { continue };
            if state == JobState::Running {
                if job.last_line != last_line {
                    job.last_line = last_line;
                    self.changed = true;
                }
            } else {
                job.state = state;
                job.ended_at = Some(exit.map_or_else(unix_now, |(_, at)| at));
                job.last_line = None;
                self.changed = true;
                ended.push(id);
            }
        }
        self.advance_stops(false);
        self.admit_queued();
        if !ended.is_empty() {
            self.publish();
            self.send(JobsMsg::Ended(ended));
        }
        self.read_log(false);
    }

    /// Moves the stops on: once the wrapper recorded the end, or after `GRACE` (or now: `force`), what is left of the
    /// group gets SIGKILL, its leader verified first; a child of this dashboard is reaped after it. A job found at
    /// start whose wrapper is gone gets nothing more.
    fn advance_stops(&mut self, force: bool) {
        let ids: Vec<String> = self.stops.keys().cloned().collect();
        for id in ids {
            let since = self.stops[&id].since;
            let Some(record) = self.jobs.get(&id).map(|j| j.record.clone()) else {
                self.stops.remove(&id);
                continue;
            };
            let owned = self.children.contains_key(&id);
            if !owned && launcher::identity(&record) != Identity::Same {
                self.stops.remove(&id);
                continue;
            }
            let ended = self.store().exit(&id).is_some();
            if !(ended || force || since.elapsed() >= GRACE) {
                continue;
            }
            // An error: the group is gone, or its leader is not the job's; nothing to send then.
            let _ = launcher::signal_job(&record, SIGKILL);
            self.stops.remove(&id);
            if let Some(mut child) = self.children.remove(&id) {
                // Its wrapper got SIGKILL, or had ended: reaped now.
                let _ = child.wait();
            }
        }
    }

    // ── commands ────────────────────────────────────────────────────────────

    fn command(&mut self, cmd: JobCmd) {
        match cmd {
            JobCmd::Enqueue(record) => self.enqueue(record),
            JobCmd::Unqueue(id) => match self.jobs.get(&id).map(|j| j.state) {
                Some(JobState::Queued) => {
                    self.jobs.jobs.retain(|j| j.id() != id);
                    self.changed = true;
                    self.publish();
                    self.send(JobsMsg::Unqueued { id });
                }
                state => {
                    self.publish();
                    self.send(JobsMsg::NotQueued { id, state });
                }
            },
            JobCmd::Stop(id) => self.stop(id),
            JobCmd::Notified(id) => {
                let Some(job) = self.jobs.get_mut(&id) else { return };
                job.record.notified = true;
                // A job that never started has no record to say it.
                if job.record.pid != 0 {
                    let record = job.record.clone();
                    if let Err(e) = self.store().save(&record) {
                        let path = self.store().file(&id, "json");
                        self.send(JobsMsg::Warn(format!("Could not save {}: {e}", path.display())));
                    }
                }
            }
            JobCmd::Clear(ids) => self.clear(ids),
            JobCmd::WatchLog(id) => {
                self.log = id.map(|id| (id, None));
                self.read_log(true);
            }
            JobCmd::Shutdown(_) => unreachable!("the loop answers it"),
        }
    }

    /// Queues a job: refused while its PR has one queued or running, here or in another dashboard; started at once
    /// when fewer than the limit run.
    fn enqueue(&mut self, record: JobRecord) {
        let id = record.id.clone();
        if let Err(e) = self.jobs.enqueue(record) {
            self.send(JobsMsg::Admitted { id, admission: Admission::Refused(e) });
            return;
        }
        self.changed = true;
        let (refused, running) = self.admit_queued_now();
        let admission = match (refused.iter().find(|(r, _)| *r == id), self.jobs.get(&id).map(|j| j.state)) {
            (Some((_, why)), _) => Admission::Refused(why.clone()),
            (None, Some(JobState::Queued)) => Admission::Queued(running),
            (None, Some(JobState::Running)) => Admission::Running,
            (None, _) => Admission::Refused(String::new()),
        };
        self.publish();
        self.send(JobsMsg::Admitted { id, admission });
    }

    /// The queued jobs try to start, at most once per `SLOW_POLL` while some wait.
    fn admit_queued(&mut self) {
        if self.jobs.queued() == 0 || self.last_admit.is_some_and(|t| t.elapsed() < SLOW_POLL) {
            return;
        }
        let (refused, _) = self.admit_queued_now();
        for (_, why) in refused {
            self.send(JobsMsg::Warn(why));
        }
    }

    /// The records of running jobs: this dashboard's (as it knows them) and the others' (verified).
    fn live_records(&self) -> Vec<JobRecord> {
        let store = self.store();
        store
            .records()
            .into_iter()
            .filter(|r| store.exit(&r.id).is_none())
            .filter(|r| match self.jobs.get(&r.id) {
                Some(j) => j.state == JobState::Running,
                None => live(r),
            })
            .collect()
    }

    /// Starts queued jobs, first in first out, while fewer than the limit run in all the dashboards that share the
    /// folder: under its lock, counted from the records read then. A queued job whose PR has a job running from
    /// another dashboard is dropped first. Gives those, (job ID, why), and how many jobs run.
    fn admit_queued_now(&mut self) -> (Vec<(String, String)>, usize) {
        self.last_admit = Some(Instant::now());
        let mut refused = Vec::new();
        let store = self.store().clone();
        let _lock = match store.lock() {
            Ok(lock) => lock,
            Err(e) => {
                let path = store.dir().join(".lock");
                self.send(JobsMsg::Warn(format!("Jobs wait: can't lock {}: {e}", path.display())));
                return (refused, self.jobs.running());
            }
        };
        let mut live = self.live_records();
        // A queued job whose PR has a job running from another dashboard: refused.
        let clashes: Vec<(String, String)> = self
            .jobs
            .jobs
            .iter()
            .filter(|j| j.state == JobState::Queued)
            .filter_map(|j| {
                let other = live.iter().find(|r| r.pr == j.record.pr)?;
                let short = PrRef::parse(&j.record.pr).short();
                let why = format!(
                    "Did not start {}: {short} already has a {} running (another dashboard)",
                    what(&j.record),
                    other.kind.name()
                );
                Some((j.id().to_string(), why))
            })
            .collect();
        if !clashes.is_empty() {
            self.jobs.jobs.retain(|j| !clashes.iter().any(|(id, _)| id == j.id()));
            self.changed = true;
            refused = clashes;
        }
        while live.len() < self.max
            && let Some(id) = self.jobs.jobs.iter().find(|j| j.state == JobState::Queued).map(|j| j.id().to_string())
        {
            let mut record = self.jobs.get(&id).expect("queued").record.clone();
            let launched = launcher::launch(&store, &mut record, unix_now());
            self.changed = true;
            let job = self.jobs.get_mut(&id).expect("queued");
            job.record = record;
            match launched {
                Ok(child) => {
                    job.state = JobState::Running;
                    live.push(job.record.clone());
                    self.children.insert(id, child);
                }
                Err(e) => {
                    job.state = JobState::Failed(None);
                    job.ended_at = Some(unix_now());
                    job.record.notified = true;
                    let text = format!("Could not start {}: {e}", what(&job.record));
                    self.send(JobsMsg::Warn(text));
                }
            }
        }
        (refused, live.len())
    }

    /// Stops a running job: its process verified, its record says so (so its end reads as stopped, not failed or
    /// lost), then its group gets SIGTERM; SIGKILL follows (`advance_stops`). A job whose process is not its wrapper
    /// any more gets no signal: it is lost when its wrapper is gone without an exit file.
    fn stop(&mut self, id: String) {
        let Some(job) = self.jobs.get(&id).filter(|j| j.state == JobState::Running) else {
            self.send(JobsMsg::StopRefused { id, why: "That job is not running".into() });
            return;
        };
        if self.stops.contains_key(&id) {
            self.send(JobsMsg::Stopping { id });
            return;
        }
        let record = job.record.clone();
        let identity = launcher::identity(&record);
        if identity != Identity::Same {
            if matches!(identity, Identity::Gone | Identity::Reused) && self.store().exit(&id).is_none() {
                if let Some(job) = self.jobs.get_mut(&id) {
                    job.state = JobState::Lost;
                    job.ended_at = Some(unix_now());
                }
                self.changed = true;
                self.publish();
                self.send(JobsMsg::Ended(vec![id.clone()]));
            }
            self.send(JobsMsg::StopRefused { id, why: launcher::UNVERIFIED.into() });
            return;
        }
        let Some(job) = self.jobs.get_mut(&id) else { return };
        job.record.stop_requested = true;
        let record = job.record.clone();
        self.changed = true;
        if let Err(e) = self.store().save(&record) {
            let path = self.store().file(&id, "json");
            self.send(JobsMsg::Warn(format!("Could not save {}: {e}", path.display())));
        }
        match launcher::signal_job(&record, SIGTERM) {
            Ok(()) => {
                self.stops.insert(id.clone(), PendingStop { since: Instant::now() });
                self.publish();
                self.send(JobsMsg::Stopping { id });
            }
            Err(_) => {
                self.publish();
                self.send(JobsMsg::StopRefused { id, why: launcher::UNVERIFIED.into() });
            }
        }
    }

    /// Deletes the finished jobs' files, the record last; a job whose files could not all go stays listed.
    fn clear(&mut self, ids: Vec<String>) {
        let (mut cleared, mut failed) = (Vec::new(), Vec::new());
        for id in ids {
            let Some(job) = self.jobs.get(&id).filter(|j| !j.state.is_active()) else { continue };
            // A job that never started has no files.
            let result = if job.record.pid == 0 { Ok(()) } else { self.store().remove(&id) };
            match result {
                Ok(()) => cleared.push(id),
                Err(e) => failed.push((id, e.to_string())),
            }
        }
        self.jobs.jobs.retain(|j| !cleared.contains(&j.record.id));
        if self.log.as_ref().is_some_and(|(id, _)| cleared.contains(id)) {
            self.log = None;
        }
        self.changed = true;
        self.publish();
        self.send(JobsMsg::Cleared { cleared, failed });
    }

    /// Sends the open log when it changed (or `now`).
    fn read_log(&mut self, now: bool) {
        let Some((id, sent)) = self.log.clone() else { return };
        let size = std::fs::metadata(self.store().file(&id, "log")).map_or(0, |m| m.len());
        if !now && sent == Some(size) {
            return;
        }
        let lines = self.store().log_tail(&id, LOG_BYTES).lines().map(launcher::clean_line).collect();
        self.log = Some((id.clone(), Some(size)));
        self.send(JobsMsg::Log { id, lines, size });
    }

    /// The dashboard quits: queued jobs are dropped (they never start); the stops under way finish, SIGKILL included,
    /// in at most `GRACE` from now. Jobs left running are not waited for.
    fn shutdown(&mut self) {
        let until = Instant::now() + GRACE;
        while !self.stops.is_empty() && Instant::now() < until {
            self.advance_stops(false);
            if !self.stops.is_empty() {
                thread::sleep(Duration::from_millis(20));
            }
        }
        self.advance_stops(true);
    }
}

/// Whether a job's wrapper is running, by its record: verified, or (a record without a start time, or `ps` failing)
/// while its PID is there.
fn live(record: &JobRecord) -> bool {
    match launcher::identity(record) {
        Identity::Same => true,
        Identity::Unknown => crate::sys::process_exists(record.pid),
        Identity::Gone | Identity::Reused => false,
    }
}

/// `the round of #823`.
fn what(record: &JobRecord) -> String {
    format!("the {} of #{}", record.kind.name(), PrRef::parse(&record.pr).number)
}
