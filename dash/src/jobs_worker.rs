//! The jobs worker: the thread that owns the jobs folder and the jobs' processes.
//!
//! Every file and process call for jobs is made here, not on the UI thread: reading and saving records, the folder's
//! lock, starting a job (`launcher::launch`), reaping it, reading its exit file and its log, verifying a job's process
//! before a signal, stopping it. A slow disk (a network home folder, a stalled mount) slows the jobs, not the keys and
//! the drawing. The app sends `JobCmd`s; the worker answers with `JobsMsg`s on the event channel, as the other workers
//! do: the list of jobs after each change, the ends, the open log.
//!
//! Stops: `K` sends SIGTERM to the job's group; the worker then waits for the wrapper's exit file, and sends SIGKILL to
//! what is left of the group once it is there or after `GRACE`.

use crate::Event;
use crate::app::WorkerMsg;
use crate::jobs::{Job, JobList, JobRecord, JobState};
use crate::launcher::{self, Store};
use crate::model::PrRef;
use crate::sys::{SIGKILL, SIGTERM, signal_group};
use std::collections::HashMap;
use std::path::PathBuf;
use std::process::Child;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// How often the worker reads the running jobs' files.
const POLL: Duration = Duration::from_millis(200);
/// SIGTERM to SIGKILL.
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
    /// The dashboard quits: answered on the channel once the worker is done.
    Shutdown(Sender<()>),
}

/// How an `Enqueue` went.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Admission {
    Running,
    /// Waiting: this many jobs run.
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

    /// Stops the worker; true when it answered in `timeout`.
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
    /// The jobs started here: reaped when they end.
    children: HashMap<String, Child>,
    stops: HashMap<String, PendingStop>,
    /// The log open in the app, and its size when last sent.
    log: Option<(String, Option<u64>)>,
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
            log: None,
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
                    let _ = reply.send(());
                    return;
                }
                Ok(cmd) => self.command(cmd),
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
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

    /// Reads the records in the folder: the jobs started before. Each one's state comes from its files and its
    /// process.
    fn restore(&mut self) {
        for record in self.store().records() {
            self.jobs.jobs.push(Job { record, state: JobState::Running, ended_at: None, last_line: None });
        }
        self.changed = true;
        self.poll();
        self.publish();
    }

    // ── the poll ────────────────────────────────────────────────────────────

    /// Whether the running job's wrapper is still there: its child, for a job started here (reaped once it ended);
    /// its PID, for one found at start.
    fn alive(&mut self, id: &str, record: &JobRecord) -> bool {
        if let Some(child) = self.children.get_mut(id) {
            return match child.try_wait() {
                Ok(None) => true,
                _ => {
                    self.children.remove(id);
                    false
                }
            };
        }
        launcher::alive(record)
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
        self.advance_stops();
        self.start_queued();
        if !ended.is_empty() {
            self.publish();
            self.send(JobsMsg::Ended(ended));
        }
        self.read_log(false);
    }

    /// Moves the stops on: once the wrapper recorded the end, or after `GRACE`, what is left of the group gets
    /// SIGKILL.
    fn advance_stops(&mut self) {
        let ids: Vec<String> = self.stops.keys().cloned().collect();
        for id in ids {
            let since = self.stops[&id].since;
            let Some(record) = self.jobs.get(&id).map(|j| j.record.clone()) else {
                self.stops.remove(&id);
                continue;
            };
            let ended = self.store().exit(&id).is_some();
            if !(ended || since.elapsed() >= GRACE) {
                continue;
            }
            signal_group(record.pgid, SIGKILL);
            self.stops.remove(&id);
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

    /// Queues a job: refused while its PR has one queued or running; started at once when fewer than the limit run.
    fn enqueue(&mut self, record: JobRecord) {
        let id = record.id.clone();
        if let Err(e) = self.jobs.enqueue(record) {
            self.send(JobsMsg::Admitted { id, admission: Admission::Refused(e) });
            return;
        }
        self.changed = true;
        self.start_queued();
        let admission = match self.jobs.get(&id).map(|j| j.state) {
            Some(JobState::Queued) => Admission::Queued(self.jobs.running()),
            Some(JobState::Running) => Admission::Running,
            _ => Admission::Refused(String::new()),
        };
        self.publish();
        self.send(JobsMsg::Admitted { id, admission });
    }

    /// Starts queued jobs, first in first out, while fewer than `dash.max_jobs` run.
    fn start_queued(&mut self) {
        while let Some(id) = self.jobs.next_to_start(self.max).map(|j| j.id().to_string()) {
            let store = self.store().clone();
            let job = self.jobs.get_mut(&id).expect("queued");
            self.changed = true;
            match launcher::launch(&store, &mut job.record, unix_now()) {
                Ok(child) => {
                    job.state = JobState::Running;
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
    }

    /// Stops a running job: its record says so first (so its end reads as stopped, not failed or lost), then its
    /// group gets SIGTERM; SIGKILL follows (`advance_stops`).
    fn stop(&mut self, id: String) {
        let Some(job) = self.jobs.get_mut(&id).filter(|j| j.state == JobState::Running) else {
            self.send(JobsMsg::StopRefused { id, why: "That job is not running".into() });
            return;
        };
        if self.stops.contains_key(&id) {
            self.send(JobsMsg::Stopping { id });
            return;
        }
        job.record.stop_requested = true;
        let record = job.record.clone();
        self.changed = true;
        if let Err(e) = self.store().save(&record) {
            let path = self.store().file(&id, "json");
            self.send(JobsMsg::Warn(format!("Could not save {}: {e}", path.display())));
        }
        signal_group(record.pgid, SIGTERM);
        self.stops.insert(id.clone(), PendingStop { since: Instant::now() });
        self.publish();
        self.send(JobsMsg::Stopping { id });
    }

    /// Deletes the finished jobs' files.
    fn clear(&mut self, ids: Vec<String>) {
        let mut cleared = Vec::new();
        for id in ids {
            if self.jobs.get(&id).is_some_and(|j| !j.state.is_active()) {
                self.store().remove(&id);
                cleared.push(id);
            }
        }
        self.jobs.jobs.retain(|j| !cleared.contains(&j.record.id));
        if self.log.as_ref().is_some_and(|(id, _)| cleared.contains(id)) {
            self.log = None;
        }
        self.changed = true;
        self.publish();
        self.send(JobsMsg::Cleared { cleared });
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
}

/// `the round of #823`.
fn what(record: &JobRecord) -> String {
    format!("the {} of #{}", record.kind.name(), PrRef::parse(&record.pr).number)
}
