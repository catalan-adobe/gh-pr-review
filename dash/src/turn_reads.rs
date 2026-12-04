//! Local acknowledgments for the actionable event behind a PR's row, one per PR: its NOW stage's (`next`: its action
//! and since when it began, with its head and my turn's event), or with an older CLI (no `next`) my turn's
//! (`turn.event`). A hold changes none: a held PR is unread on the same terms as the others, and putting one on hold
//! or taking it off reads or lights nothing.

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
    /// Each PR's last head commit known this session: a list that couldn't read it (`null`, a partial answer) is no
    /// push.
    heads: BTreeMap<String, String>,
}

/// A PR can be listed as different accounts on the same host; one account's turn is not the other's.
fn key(pr: &Pr) -> String {
    format!("{} {}", pr.key.to_ascii_lowercase(), pr.account.as_deref().unwrap_or("").to_ascii_lowercase())
}

/// The event the dot marks unread until it is opened, if any: a NOW stage, `<action> <since> <head> <turn.event>` (a
/// new request on the same commit is a new since; a push on a request standing is a new head, whoever's turn it is: a
/// review is dated by its request). The parts the CLI doesn't give (since unknown, an older CLI's head, no turn of
/// mine) are left out. None depends on a hold: the CLI reads them from the PR's facts. With an older CLI (no `next`),
/// my turn's event. None on a replaced PR.
pub fn event(pr: &Pr) -> Option<String> {
    token(pr, pr.head.as_deref())
}

/// `event`, with `head` for the PR's head commit.
fn token(pr: &Pr, head: Option<&str>) -> Option<String> {
    if pr.is_superseded() {
        return None;
    }
    let Some(next) = &pr.next else {
        return pr.my_turn().then(|| pr.turn.event.clone()).flatten();
    };
    if next.stage != Stage::Now {
        return None;
    }
    let mut token = next.action.clone().unwrap_or_else(|| next.text.clone());
    for part in [next.since.as_deref(), head, pr.turn.event.as_deref()].into_iter().flatten() {
        token.push(' ');
        token.push_str(part);
    }
    Some(token)
}

impl TurnReads {
    pub fn new(seen: Option<Seen>) -> Self {
        Self { seen, changes: None, heads: BTreeMap::new() }
    }

    /// The event the dot marks unread on `pr` (`event`), its head the last known when the list couldn't read it.
    pub fn event(&self, pr: &Pr) -> Option<String> {
        token(pr, pr.head.as_deref().or_else(|| self.heads.get(&key(pr)).map(String::as_str)))
    }

    pub fn observe(&mut self, status: &Status) {
        for pr in &status.prs {
            if let Some(head) = &pr.head {
                self.heads.insert(key(pr), head.clone());
            }
        }
        if !status.accounts.is_empty() && !status.accounts.iter().any(|a| a.ok) {
            return;
        }
        if self.seen.is_none() {
            // An older CLI can't identify these turns. Baseline them on the first refresh after it is upgraded.
            if status.prs.iter().any(|pr| pr.next.is_none() && pr.my_turn() && pr.turn.event.is_none()) {
                return;
            }
            self.seen = Some(Seen::new());
            self.changes = Some(Changes::new());
            for pr in &status.prs {
                if let Some(event) = self.event(pr) {
                    self.mark(pr, &event);
                }
            }
        } else if let Some(seen) = self.seen.as_mut() {
            // Forget an acknowledgment when the stage leaves NOW (the turn passes). The same event can come back
            // later. Don't forget absent PRs: a partial refresh, temporary filter or mute can hide them.
            for pr in &status.prs {
                if token(pr, None).is_none() {
                    let key = key(pr);
                    if seen.remove(&key).is_some() {
                        self.changes.get_or_insert_default().insert(key, None);
                    }
                }
            }
        }
    }

    pub fn unread(&self, pr: &Pr) -> bool {
        self.seen
            .as_ref()
            .zip(self.event(pr))
            .is_some_and(|(seen, event)| seen.get(&key(pr)).is_none_or(|s| *s != event))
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
    use crate::model::{Turn, Who, parse_status};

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

    fn next(stage: &str, since: Option<&str>, held: bool) -> Status {
        let hold = held.then(|| serde_json::json!({"note": null, "since": "2026-11-24", "lane": null}));
        parse_status(
            &serde_json::json!({
                "schema": 1,
                "prs": [{"key": "github.com/o/r#1", "account": "alice",
                    "turn": {"who": "me", "event": "[\"request\",\"a\"]"},
                    "next": {"stage": stage, "action": "review", "text": "Review", "since": since}, "hold": hold}]
            })
            .to_string(),
        )
        .unwrap()
    }

    /// With `next`, the event is its NOW stage's, held or not: its action, since and my turn's event.
    #[test]
    fn the_event_is_the_now_stages_held_or_not() {
        let at = |stage, since, held| event(&next(stage, since, held).prs[0]);
        let token = r#"review 2026-11-26T10:00:00Z ["request","a"]"#;
        assert_eq!(at("now", Some("2026-11-26T10:00:00Z"), false).as_deref(), Some(token));
        assert_eq!(at("now", Some("2026-11-26T10:00:00Z"), true), at("now", Some("2026-11-26T10:00:00Z"), false));
        assert_eq!(at("now", None, true).as_deref(), Some(r#"review ["request","a"]"#), "since unknown: the rest");
        assert_eq!(at("wait", Some("2026-11-26T10:00:00Z"), false), None);
        assert_eq!(at("hand", Some("2026-11-26T10:00:00Z"), true), None);

        let mut reads = TurnReads::default();
        let first = next("now", Some("2026-11-26T10:00:00Z"), false);
        reads.observe(&first);
        let held = next("now", Some("2026-11-26T10:00:00Z"), true);
        reads.observe(&held);
        assert!(!reads.unread(&held.prs[0]), "a hold is no news");
        let again = next("now", Some("2026-11-27T10:00:00Z"), true);
        reads.observe(&again);
        assert!(reads.unread(&again.prs[0]), "asked again while held");
        reads.mark(&again.prs[0], &event(&again.prs[0]).unwrap());
        let resumed = next("now", Some("2026-11-27T10:00:00Z"), false);
        reads.observe(&resumed);
        assert!(!reads.unread(&resumed.prs[0]), "opened while held: read off hold");
    }

    /// Another reviewer approved (merge: no event of mine) while my review is requested again: a push is news, the
    /// request dated as it was.
    #[test]
    fn a_push_on_a_standing_request_is_news_whoever_s_turn() {
        let at = |head: Option<&str>| {
            let mut status = next("now", Some("2026-11-26T10:00:00Z"), false);
            let pr = &mut status.prs[0];
            pr.turn = Turn { who: Who::Merge, reason: Some("approved by carol".into()), event: None };
            pr.head = head.map(str::to_string);
            status
        };
        let mut reads = TurnReads::default();
        let before = at(Some("a1"));
        reads.observe(&before);
        assert!(!reads.unread(&before.prs[0]));
        let after = at(Some("b2"));
        reads.observe(&after);
        assert!(reads.unread(&after.prs[0]), "{:?}", event(&after.prs[0]));
        assert_eq!(event(&at(None).prs[0]).as_deref(), Some("review 2026-11-26T10:00:00Z"), "an older CLI: no head");
    }

    /// A list that couldn't read a PR's head (`null`) is no push: its last known head stands, until another comes.
    #[test]
    fn an_unknown_head_is_not_a_push() {
        let at = |head: Option<&str>| {
            let mut status = next("now", Some("2026-11-26T10:00:00Z"), false);
            status.prs[0].head = head.map(str::to_string);
            status
        };
        let mut reads = TurnReads::default();
        for (head, unread) in
            [(Some("a1"), false), (None, false), (Some("a1"), false), (None, false), (Some("b2"), true)]
        {
            let status = at(head);
            reads.observe(&status);
            assert_eq!(reads.unread(&status.prs[0]), unread, "{head:?}");
        }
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
