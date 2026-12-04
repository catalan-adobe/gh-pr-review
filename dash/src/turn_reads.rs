//! Local acknowledgments for the actionable event behind a PR's row: my turn's (`turn.event`) on a PR not on hold; on a
//! held PR, its stage becoming NOW with a new `next.since`, after it was put on hold.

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

/// The event the dot marks unread until it is opened, if any. A held PR stays held: its activity shows when its stage
/// becomes NOW, from the day it was put on hold on (`now <since>`).
pub fn event(pr: &Pr) -> Option<String> {
    let Some(hold) = &pr.hold else {
        return pr.my_turn().then(|| pr.turn.event.clone()).flatten();
    };
    let since = pr.since().filter(|_| pr.stage() == Stage::Now)?;
    let held = hold.since.as_deref().unwrap_or_default();
    (since.get(..10).unwrap_or(since) >= held.get(..10).unwrap_or(held)).then(|| format!("now {since}"))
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
            if status.prs.iter().any(|pr| !pr.is_held() && pr.my_turn() && pr.turn.event.is_none()) {
                return;
            }
            self.seen = Some(Seen::new());
            self.changes = Some(Changes::new());
            for pr in &status.prs {
                if let Some(event) = event(pr) {
                    self.mark(pr, &event);
                }
            }
        } else if let Some(seen) = self.seen.as_mut() {
            // Forget an acknowledgment when the turn passes. The same request/check can come back later.
            // Don't forget absent PRs: a partial refresh, temporary filter or mute can hide them.
            for pr in &status.prs {
                if event(pr).is_none() {
                    let key = key(pr);
                    if seen.remove(&key).is_some() {
                        self.changes.get_or_insert_default().insert(key, None);
                    }
                }
            }
        }
    }

    pub fn unread(&self, pr: &Pr) -> bool {
        self.seen.as_ref().zip(event(pr)).is_some_and(|(seen, event)| seen.get(&key(pr)).is_none_or(|s| *s != event))
    }

    pub fn mark(&mut self, pr: &Pr, event: &str) {
        if let Some(seen) = self.seen.as_mut() {
            let key = key(pr);
            if seen.get(&key).is_none_or(|s| s != event) {
                seen.insert(key.clone(), event.into());
                self.changes.get_or_insert_default().insert(key, Some(event.into()));
            }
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
