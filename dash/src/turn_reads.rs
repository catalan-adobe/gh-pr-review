//! Local acknowledgments for the actionable event behind a PR's row. Two per PR, side by side, independent: my turn's
//! (`turn.event`), and its held one (its stage becoming NOW with a new `next.since`, after it was put on hold). The dot
//! shows the one that applies: the held one on a held PR, my turn's on the others. A hold reads and drops neither: an
//! unchanged turn is as read after a hold as before it.

use crate::config_edit;
use crate::model::{Pr, Stage, Status};
use std::collections::BTreeMap;
use std::path::Path;

pub type Seen = BTreeMap<String, String>;
pub type Changes = BTreeMap<String, Option<String>>;

#[derive(Default)]
pub struct TurnReads {
    /// None until the first fresh list; an empty file still means the baseline has been taken.
    seen: Option<Seen>,
    changes: Option<Changes>,
}

/// A PR can be listed as different accounts on the same host; one account's turn is not the other's.
fn key(pr: &Pr) -> String {
    format!("{} {}", pr.key.to_ascii_lowercase(), pr.account.as_deref().unwrap_or("").to_ascii_lowercase())
}

/// Where the held event's acknowledgment is kept: next to my turn's.
fn held_key(pr: &Pr) -> String {
    format!("{} held", key(pr))
}

/// My turn's event, held or not.
pub fn turn_event(pr: &Pr) -> Option<String> {
    pr.my_turn().then(|| pr.turn.event.clone()).flatten()
}

/// A held PR's event: its stage became NOW, on or after the day it was put on hold (`now <since>`).
pub fn held_event(pr: &Pr) -> Option<String> {
    let hold = pr.hold.as_ref()?;
    let since = pr.since().filter(|_| pr.stage() == Stage::Now)?;
    let held = hold.since.as_deref().unwrap_or_default();
    (since.get(..10).unwrap_or(since) >= held.get(..10).unwrap_or(held)).then(|| format!("now {since}"))
}

/// The event the dot marks unread until it is opened, if any: the held one on a held PR, my turn's on the others.
pub fn event(pr: &Pr) -> Option<String> {
    if pr.is_held() { held_event(pr) } else { turn_event(pr) }
}

/// Where the acknowledgment of `event(pr)` is kept.
fn slot(pr: &Pr) -> String {
    if pr.is_held() { held_key(pr) } else { key(pr) }
}

impl TurnReads {
    pub fn new(seen: Option<Seen>) -> Self {
        Self { seen, changes: None }
    }

    pub fn observe(&mut self, status: &Status) {
        if !status.accounts.is_empty() && !status.accounts.iter().any(|a| a.ok) {
            return;
        }
        if self.seen.is_none() {
            // An older CLI can't identify these turns. Baseline them on the first refresh after it is upgraded.
            if status.prs.iter().any(|pr| pr.my_turn() && pr.turn.event.is_none()) {
                return;
            }
            self.seen = Some(Seen::new());
            self.changes = Some(Changes::new());
            for pr in &status.prs {
                for (slot, event) in [(key(pr), turn_event(pr)), (held_key(pr), held_event(pr))] {
                    if let Some(event) = event {
                        self.acknowledge(slot, &event);
                    }
                }
            }
        } else {
            // Forget an acknowledgment when its event passes: the turn (not while the PR is held: it comes back as it
            // was), the held activity. The same request/check can come back later. Don't forget absent PRs: a partial
            // refresh, temporary filter or mute can hide them.
            for pr in &status.prs {
                if !pr.is_held() && turn_event(pr).is_none() {
                    self.forget(key(pr));
                }
                if held_event(pr).is_none() {
                    self.forget(held_key(pr));
                }
            }
        }
    }

    pub fn unread(&self, pr: &Pr) -> bool {
        self.seen.as_ref().zip(event(pr)).is_some_and(|(seen, event)| seen.get(&slot(pr)).is_none_or(|s| *s != event))
    }

    /// Acknowledges `event`, the one the dot marks on `pr` (`event(pr)`).
    pub fn mark(&mut self, pr: &Pr, event: &str) {
        self.acknowledge(slot(pr), event);
    }

    /// Drops my turn's acknowledgment: its event is unread again, unchanged or not.
    pub fn forget_turn(&mut self, pr: &Pr) {
        self.forget(key(pr));
    }

    fn acknowledge(&mut self, slot: String, event: &str) {
        if let Some(seen) = self.seen.as_mut()
            && seen.get(&slot).is_none_or(|s| s != event)
        {
            seen.insert(slot.clone(), event.into());
            self.changes.get_or_insert_default().insert(slot, Some(event.into()));
        }
    }

    fn forget(&mut self, slot: String) {
        if let Some(seen) = self.seen.as_mut()
            && seen.remove(&slot).is_some()
        {
            self.changes.get_or_insert_default().insert(slot, None);
        }
    }

    pub fn take_changes(&mut self) -> Option<Changes> {
        self.changes.take()
    }
}

fn read(path: &Path, target: &Path) -> Result<Option<Seen>, String> {
    config_edit::read(path, target)?
        .map(|(_, object)| {
            serde_json::from_value(serde_json::Value::Object(object)).map_err(|e| format!("{}: {e}", path.display()))
        })
        .transpose()
}

pub fn load(path: &Path) -> Result<Option<Seen>, String> {
    read(path, &config_edit::target(path)?)
}

/// Read and merge under the lock so two dashboards don't lose acknowledgments for different PRs.
pub fn save(path: &Path, changes: Changes) -> Result<(), String> {
    let target = config_edit::target(path)?;
    let _lock = config_edit::lock(path, &target)?;
    let current = read(path, &target)?;
    let mut seen = current.clone().unwrap_or_default();
    for (key, event) in changes {
        if let Some(event) = event {
            seen.insert(key, event);
        } else {
            seen.remove(&key);
        }
    }
    if current.as_ref() == Some(&seen) {
        return Ok(());
    }
    let text = serde_json::to_string(&seen).map_err(|e| e.to_string())?;
    config_edit::write(path, &target, &text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::parse_status;

    fn status(who: &str, event: &str, title: &str) -> Status {
        parse_status(
            &serde_json::json!({
                "schema": 1,
                "prs": [{"key": "github.com/o/r#1", "account": "alice", "title": title,
                    "turn": {"who": who, "event": event}}]
            })
            .to_string(),
        )
        .unwrap()
    }

    #[test]
    fn baseline_metadata_changes_new_activity_and_returning_turns() {
        let mut reads = TurnReads::default();
        let initial = status("me", "review 1", "title");
        reads.observe(&initial);
        assert!(!reads.unread(&initial.prs[0]));
        let renamed = status("me", "review 1", "different title");
        reads.observe(&renamed);
        assert!(!reads.unread(&renamed.prs[0]));
        let new_turn = status("me", "review 2", "different title");
        reads.observe(&new_turn);
        let pr = &new_turn.prs[0];
        assert!(reads.unread(pr));
        reads.mark(pr, &event(pr).unwrap());
        assert!(!reads.unread(pr));
        reads.observe(&Status::default()); // a PR hidden from the list isn't necessarily a change of turn
        assert!(!reads.unread(pr));
        let mut other_account = pr.clone();
        other_account.account = Some("bob".into());
        assert!(reads.unread(&other_account));
        reads.observe(&status("author", "", "different title"));
        reads.observe(&new_turn);
        assert!(reads.unread(pr));
    }

    fn held(stage: &str, since: &str, held_since: &str) -> Status {
        parse_status(
            &serde_json::json!({
                "schema": 1,
                "prs": [{"key": "github.com/o/r#1", "account": "alice", "turn": {"who": "me", "event": "review 1"},
                    "next": {"stage": stage, "text": "x", "since": since},
                    "hold": {"note": null, "since": held_since, "lane": null}}]
            })
            .to_string(),
        )
        .unwrap()
    }

    /// A held PR stays held: it is unread when its stage becomes NOW with a new `since`, on or after the day it was
    /// put on hold; its turn's event does not count.
    #[test]
    fn a_held_pr_is_unread_on_new_activity() {
        let mut reads = TurnReads::default();
        let before = held("now", "2026-11-20T10:00:00Z", "2026-11-24");
        reads.observe(&before);
        assert_eq!(event(&before.prs[0]), None, "activity from before the hold is not news");
        let waiting = held("wait", "2026-11-25T10:00:00Z", "2026-11-24");
        reads.observe(&waiting);
        assert!(!reads.unread(&waiting.prs[0]));
        let now = held("now", "2026-11-26T10:00:00Z", "2026-11-24");
        reads.observe(&now);
        let pr = &now.prs[0];
        assert_eq!(event(pr).as_deref(), Some("now 2026-11-26T10:00:00Z"));
        assert!(reads.unread(pr));
        reads.mark(pr, &event(pr).unwrap());
        assert!(!reads.unread(pr));
        let again = held("now", "2026-11-27T10:00:00Z", "2026-11-24");
        reads.observe(&again);
        assert!(reads.unread(&again.prs[0]));
    }

    /// The two acknowledgments are kept apart: a held PR keeps its turn's (it comes back read when the hold ends,
    /// unchanged), and a PR off hold drops its held one.
    #[test]
    fn a_hold_keeps_the_turns_acknowledgment() {
        let mut reads = TurnReads::new(Some(Seen::new()));
        let turn = status("me", "review 1", "title");
        reads.observe(&turn);
        reads.mark(&turn.prs[0], "review 1");
        let held = held("now", "2026-11-26T10:00:00Z", "2026-11-24");
        reads.observe(&held);
        assert!(reads.unread(&held.prs[0]), "the held event is its own");
        reads.mark(&held.prs[0], &event(&held.prs[0]).unwrap());
        assert_eq!(
            reads.seen.as_ref().unwrap().keys().collect::<Vec<_>>(),
            ["github.com/o/r#1 alice", "github.com/o/r#1 alice held"]
        );
        reads.observe(&turn);
        assert!(!reads.unread(&turn.prs[0]), "off hold: the turn read before");
        assert_eq!(reads.seen.as_ref().unwrap().len(), 1, "the held acknowledgment dropped off hold");
        reads.forget_turn(&turn.prs[0]);
        assert!(reads.unread(&turn.prs[0]));
    }

    #[test]
    fn acknowledgments_persist_and_writers_merge_different_prs() {
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("gh-pr-review-turn-reads-{}-{stamp}", std::process::id()));
        let path = dir.join("test.json");
        let first = status("me", "review 1", "title");
        let mut tracker = TurnReads::new(load(&path).unwrap());
        tracker.observe(&first);
        save(&path, tracker.take_changes().unwrap()).unwrap();
        let mut second = status("me", "review 1", "other PR");
        second.prs[0].key = "github.com/o/r#2".to_string();
        let mut another_dashboard = TurnReads::new(load(&path).unwrap());
        another_dashboard.mark(&second.prs[0], "review 1");
        save(&path, another_dashboard.take_changes().unwrap()).unwrap();
        tracker.mark(&first.prs[0], "review 2");
        save(&path, tracker.take_changes().unwrap()).unwrap();
        let restarted = TurnReads::new(load(&path).unwrap());
        std::fs::remove_dir_all(dir).unwrap();
        assert!(restarted.unread(&first.prs[0]));
        assert!(!restarted.unread(&status("me", "review 2", "title").prs[0]));
        assert!(!restarted.unread(&second.prs[0]));
    }
}
