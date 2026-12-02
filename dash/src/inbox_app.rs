//! The app's side of the shepherd: its drafts (`shepherd inbox --json`, read in a worker on start, with every status
//! refresh and after each shepherd action), the Inbox view (`I`) and the Shepherd tab, `s` (the shepherd on a PR, as a
//! job), `A` (approve, after a confirm that shows the exact text), `E` (edit, in `$EDITOR`) and `X` (reject, with a
//! reason).
//!
//! Approve and reject are short CLI commands run in a worker, not jobs: their answer goes on the message line, then the
//! inbox and the status are read again. Edit hands the terminal over to `gh pr-review shepherd edit <id>`.

use crate::app::{App, Effect};
use crate::model::{Inbox, Proposal};

/// What `shepherd approve` or `reject` does to a draft.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShepherdOp {
    /// `shepherd approve <id> -y`: it posts.
    Approve(String),
    /// `shepherd reject <id> [--reason <text>]`.
    Reject { id: String, reason: String },
}

impl ShepherdOp {
    pub fn id(&self) -> &str {
        match self {
            ShepherdOp::Approve(id) | ShepherdOp::Reject { id, .. } => id,
        }
    }
}

/// A shepherd command for the worker; `id` tells its answer from another's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShepherdRequest {
    pub id: u64,
    pub op: ShepherdOp,
}

/// The drafts, how their reads go, and the Inbox view's place.
#[derive(Debug, Clone, Default)]
pub struct InboxState {
    /// The last inbox read that succeeded, kept while it is read again and when that fails.
    pub data: Option<Inbox>,
    /// The last read's error; none after a success.
    pub error: Option<String>,
    /// Reads asked for and answered, one at a time: a read asked for while one runs follows it (`again`).
    pub(crate) seq: u64,
    pub(crate) done: u64,
    pub(crate) reading: Option<u64>,
    /// Unix seconds: when the read running (or the last one) started.
    pub(crate) started_at: i64,
    pub(crate) again: bool,
    /// The shepherd command running (approve, reject): its request and the draft's id.
    pub busy: Option<(u64, ShepherdOp)>,
}

impl InboxState {
    /// The pending drafts, newest first; none before the first read.
    pub fn pending(&self) -> Vec<&Proposal> {
        self.data.as_ref().map(Inbox::pending).unwrap_or_default()
    }

    /// The PR's pending drafts, newest first.
    pub fn for_pr(&self, key: &str) -> Vec<&Proposal> {
        self.data.as_ref().map(|i| i.for_pr(key)).unwrap_or_default()
    }

    pub fn count(&self) -> usize {
        self.pending().len()
    }
}

impl App {
    /// Reads the inbox: now, or after the read running.
    pub(crate) fn read_inbox(&mut self) {
        if self.inbox.reading.is_some() {
            self.inbox.again = true;
            return;
        }
        self.inbox.seq += 1;
        self.inbox.reading = Some(self.inbox.seq);
        self.inbox.started_at = crate::jobs_app::unix_now();
        self.effects.push(Effect::Inbox(self.inbox.seq));
    }

    /// Takes the inbox (fixtures, tests): as a read's answer.
    pub fn set_inbox(&mut self, result: Result<Inbox, String>) {
        self.inbox.seq += 1;
        self.inbox.reading = Some(self.inbox.seq);
        self.inbox_answered(self.inbox.seq, result);
    }

    /// A read answered: a failure keeps the drafts read before. A read asked for meanwhile starts.
    pub(crate) fn inbox_answered(&mut self, id: u64, result: Result<Inbox, String>) {
        if self.inbox.reading != Some(id) {
            return;
        }
        self.inbox.reading = None;
        self.inbox.done = id;
        match result {
            Ok(inbox) => {
                self.inbox.data = Some(inbox);
                self.inbox.error = None;
            }
            Err(e) => self.inbox.error = Some(e),
        }
        if self.inbox.again {
            self.inbox.again = false;
            self.read_inbox();
        }
    }
}

impl App {
    /// Approve or reject answered: its line on the message line (the URLs it posted; why not, a stale draft's
    /// reason), then the inbox and the status are read again, whichever way it went (a stale draft left the inbox).
    pub(crate) fn shepherd_answered(&mut self, id: u64, op: ShepherdOp, result: Result<String, String>) {
        if self.inbox.busy.as_ref().is_some_and(|(b, _)| *b == id) {
            self.inbox.busy = None;
        }
        let (done, failed) = match op {
            ShepherdOp::Approve(_) => ("Approved", "Not approved"),
            ShepherdOp::Reject { .. } => ("Rejected", "Not rejected"),
        };
        match result {
            Ok(line) if line.is_empty() => self.info(format!("{done} {}", op.id())),
            Ok(line) => self.info(line),
            Err(e) => self.warn(format!("{failed} {}: {e}", op.id())),
        }
        self.read_inbox();
        if self.refreshing {
            self.refresh_again = true;
        } else {
            self.start_refresh();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::WorkerMsg;
    use crate::config::Config;
    use crate::keys::Keymap;
    use crate::model::parse_inbox;
    use crate::theme::{Mode, Theme};

    fn app() -> App {
        App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default())
    }

    fn inbox(ids: &[&str]) -> Inbox {
        let items: Vec<String> = ids
            .iter()
            .map(|id| format!(r#"{{"id":"{id}","key":"github.com/o/r#1","action":"comment.nudge","state":"pending"}}"#))
            .collect();
        parse_inbox(&format!(r#"{{"schema":1,"proposals":[{}]}}"#, items.join(","))).unwrap()
    }

    fn inbox_reads(app: &App) -> Vec<u64> {
        app.effects
            .iter()
            .filter_map(|e| match e {
                Effect::Inbox(id) => Some(*id),
                _ => None,
            })
            .collect()
    }

    /// The inbox is read on start and with every status refresh, one read at a time: one asked for while one runs
    /// follows it. A failed read keeps the drafts on screen, with its error.
    #[test]
    fn the_inbox_is_read_with_the_status() {
        let mut app = app();
        app.start();
        assert_eq!(inbox_reads(&app), [1]);
        app.effects.clear();
        app.on_worker(WorkerMsg::Inbox { id: 1, result: Ok(inbox(&["a"])) });
        assert_eq!(app.inbox.count(), 1);
        app.on_worker(WorkerMsg::Status { cached: false, result: Err("down".into()) });
        app.refresh();
        assert_eq!(inbox_reads(&app), [2]);
        assert_eq!(app.effects.last(), Some(&Effect::Refresh), "the status read is the last effect");
        // Another read while it runs: after it.
        app.read_inbox();
        assert_eq!(inbox_reads(&app), [2]);
        app.effects.clear();
        app.on_worker(WorkerMsg::Inbox { id: 2, result: Err("shepherd inbox --json: exited with code 1".into()) });
        assert_eq!(inbox_reads(&app), [3]);
        assert_eq!(app.inbox.count(), 1, "the drafts read before stay");
        assert!(app.inbox.error.as_deref().is_some_and(|e| e.contains("code 1")));
        // A late answer to an older read is not taken.
        app.on_worker(WorkerMsg::Inbox { id: 2, result: Ok(inbox(&[])) });
        assert_eq!(app.inbox.count(), 1);
        app.on_worker(WorkerMsg::Inbox { id: 3, result: Ok(inbox(&["a", "b"])) });
        assert_eq!((app.inbox.count(), app.inbox.error.as_deref()), (2, None));
    }
}
