//! The list's groups: the PRs listed, grouped and ordered as the list shows them.
//!
//! By repository, the default view: one group per repository, the most urgent first (a NOW row, then HAND, then WAIT),
//! then the one with the latest update (of any of its PRs). The held PRs are in none of them: they are in ON HOLD,
//! last. Rows are ordered the same way in every group: NOW, HAND, WAIT, a superseded PR last, then the most recently
//! updated first. A second grouping
//! (by lane) only needs its own `GroupId`s and their order: the rows, the counts and the folds are the same.

use crate::model::{Pr, PrRef, Stage, Status, parse_time};
use std::collections::{HashMap, HashSet};

/// How the list is grouped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Grouping {
    #[default]
    Repository,
}

/// A group of the list, as it is remembered (folds) and found again after a refresh.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum GroupId {
    /// A repository: `host` is the PR key's (`github.com`, or a GitHub Enterprise host).
    Repo { host: String, owner: String, repo: String },
    /// The PRs on hold, by themselves or through their lane.
    OnHold,
}

impl GroupId {
    /// The PR's group in `grouping`.
    pub fn of(pr: &Pr, grouping: Grouping) -> GroupId {
        if pr.is_held() {
            return GroupId::OnHold;
        }
        match grouping {
            Grouping::Repository => {
                let PrRef { host, owner, repo, .. } = pr.pr_ref();
                GroupId::Repo { host, owner, repo }
            }
        }
    }
}

/// How many PRs are at each stage, and on hold. A held PR counts as held only.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Counts {
    pub now: usize,
    pub hand: usize,
    pub wait: usize,
    pub hold: usize,
}

impl Counts {
    pub fn add(&mut self, pr: &Pr) {
        if pr.is_held() {
            self.hold += 1;
            return;
        }
        match pr.stage() {
            Stage::Now => self.now += 1,
            Stage::Hand => self.hand += 1,
            Stage::Wait => self.wait += 1,
        }
    }

    pub fn stage(&self, stage: Stage) -> usize {
        match stage {
            Stage::Now => self.now,
            Stage::Hand => self.hand,
            Stage::Wait => self.wait,
        }
    }

    /// The counts of the PRs `listed` (indexes into `prs`).
    pub fn of(prs: &[Pr], listed: &[usize]) -> Counts {
        let mut c = Counts::default();
        for pr in listed.iter().filter_map(|i| prs.get(*i)) {
            c.add(pr);
        }
        c
    }
}

/// A group's header: the group, its counts (all its rows, folded or not), and whether it is folded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Head {
    pub id: GroupId,
    pub counts: Counts,
    pub folded: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ListRow {
    Header(Head),
    /// An index into `status.prs`.
    Pr(usize),
}

fn updated(pr: &Pr) -> i64 {
    pr.updated_at.as_deref().and_then(parse_time).unwrap_or(0)
}

/// A row's place in its group: NOW, HAND, WAIT, a superseded PR last; then the most recently updated first; then the
/// key, so that the order never depends on the input's.
fn row_order(pr: &Pr) -> (bool, Stage, i64, &str) {
    (pr.is_superseded(), pr.stage(), -updated(pr), pr.key.as_str())
}

/// A group's place: ON HOLD last; then its most urgent row (a superseded PR's stage only when they all are); then its
/// latest update, of any of its rows, the latest first.
fn group_order(id: &GroupId, members: &[&Pr]) -> (bool, (bool, Stage), i64) {
    let urgent = members.iter().map(|pr| (pr.is_superseded(), pr.stage())).min().unwrap_or((true, Stage::Wait));
    let latest = members.iter().map(|pr| updated(pr)).max().unwrap_or(0);
    (*id == GroupId::OnHold, urgent, -latest)
}

/// The list's rows: the PRs `listed` (indexes into `status.prs`) grouped by `grouping`, a header before each group, and
/// no PR rows under a group in `folded`.
pub fn rows(status: &Status, listed: &[usize], grouping: Grouping, folded: &HashSet<GroupId>) -> Vec<ListRow> {
    let prs = &status.prs;
    let mut groups: HashMap<GroupId, Vec<usize>> = HashMap::new();
    for &i in listed {
        if let Some(pr) = prs.get(i) {
            groups.entry(GroupId::of(pr, grouping)).or_default().push(i);
        }
    }
    let mut groups: Vec<(GroupId, Vec<usize>)> = groups.into_iter().collect();
    for (_, members) in &mut groups {
        members.sort_by(|a, b| row_order(&prs[*a]).cmp(&row_order(&prs[*b])));
    }
    groups.sort_by_cached_key(|(id, rows)| {
        let members: Vec<&Pr> = rows.iter().map(|i| &prs[*i]).collect();
        (group_order(id, &members), id.clone())
    });
    let mut rows = Vec::with_capacity(listed.len() + groups.len());
    for (id, members) in groups {
        let is_folded = folded.contains(&id);
        rows.push(ListRow::Header(Head { counts: Counts::of(prs, &members), folded: is_folded, id }));
        if !is_folded {
            rows.extend(members.into_iter().map(ListRow::Pr));
        }
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::parse_status;

    /// PRs as `(key, stage, updated, extra)`: `extra` is JSON fields of the PR (a hold, a superseding PR).
    fn status(prs: &[(&str, &str, &str, &str)]) -> Status {
        let prs: Vec<String> = prs
            .iter()
            .map(|(key, stage, updated, extra)| {
                format!(
                    r#"{{"key":"{key}","updated_at":"2026-12-0{updated}T10:00:00Z","next":{{"stage":"{stage}","text":"x"}}{extra}}}"#
                )
            })
            .collect();
        parse_status(&format!(r#"{{"schema":1,"prs":[{}]}}"#, prs.join(","))).unwrap()
    }

    fn shown(status: &Status, rows: &[ListRow]) -> Vec<String> {
        rows.iter()
            .map(|r| match r {
                ListRow::Header(h) => {
                    let name = match &h.id {
                        GroupId::Repo { host, repo, .. } => format!("{repo}@{host}"),
                        GroupId::OnHold => "ON HOLD".into(),
                    };
                    let c = h.counts;
                    let fold = if h.folded { " folded" } else { "" };
                    format!("## {name} {}/{}/{}/{}{fold}", c.now, c.hand, c.wait, c.hold)
                }
                ListRow::Pr(i) => status.prs[*i].key.rsplit('/').next().unwrap().to_string(),
            })
            .collect()
    }

    fn all(status: &Status) -> Vec<usize> {
        (0..status.prs.len()).collect()
    }

    /// Repositories by their most urgent row, then their latest update; rows NOW, HAND, WAIT, then the last updated
    /// first, a superseded PR last; held PRs in ON HOLD, last, by the same order.
    #[test]
    fn repositories_by_urgency_and_rows_by_stage() {
        let s = status(&[
            ("github.com/o/api#1", "wait", "9", ""),
            ("github.com/o/api#2", "hand", "1", ""),
            ("github.com/o/web#3", "now", "2", ""),
            ("github.com/o/web#4", "now", "3", r#","superseded_by":"github.com/o/web#3""#),
            ("github.com/o/web#5", "wait", "8", ""),
            ("ghe.example.com/o/web#6", "now", "4", ""),
            ("github.com/o/docs#7", "wait", "5", ""),
            ("github.com/o/api#8", "now", "7", r#","hold":{"note":"later","since":"2026-12-01","lane":null}"#),
            ("github.com/o/web#9", "wait", "6", r#","hold":{"note":null,"since":null,"lane":"Proxy"}"#),
            ("github.com/o/api#10", "hand", "2", ""),
        ]);
        let rows = rows(&s, &all(&s), Grouping::Repository, &HashSet::new());
        assert_eq!(
            shown(&s, &rows),
            [
                // Two repositories with a NOW: the one updated last first (web#5, a WAIT, on day 8); the same name on
                // two hosts, two groups.
                "## web@github.com 2/0/1/0",
                "web#3",
                "web#5",
                // Superseded: last in its repository, whatever its stage.
                "web#4",
                "## web@ghe.example.com 1/0/0/0",
                "web#6",
                "## api@github.com 0/2/1/0",
                "api#10",
                "api#2",
                "api#1",
                "## docs@github.com 0/0/1/0",
                "docs#7",
                "## ON HOLD 0/0/0/2",
                "api#8",
                "web#9",
            ]
        );
    }

    /// A repository's place is its most urgent stage, then its latest update, of any of its rows: A (NOW on Monday, a
    /// WAIT on Friday) before B (NOW on Thursday), though B's NOW is the later one.
    #[test]
    fn repositories_by_their_latest_update_not_their_first_rows() {
        let s = status(&[
            ("github.com/o/a#1", "now", "1", ""),
            ("github.com/o/a#2", "wait", "5", ""),
            ("github.com/o/b#3", "now", "4", ""),
        ]);
        let rows = rows(&s, &all(&s), Grouping::Repository, &HashSet::new());
        assert_eq!(shown(&s, &rows), ["## a@github.com 1/0/1/0", "a#1", "a#2", "## b@github.com 1/0/0/0", "b#3"]);
    }

    /// A folded group keeps its header and counts, and lists no rows; a filtered-out PR is in no count.
    #[test]
    fn folded_groups_keep_their_counts() {
        let s = status(&[
            ("github.com/o/api#1", "now", "1", ""),
            ("github.com/o/api#2", "wait", "2", ""),
            ("github.com/o/web#3", "hand", "3", ""),
        ]);
        let api = GroupId::Repo { host: "github.com".into(), owner: "o".into(), repo: "api".into() };
        let folded = HashSet::from([api, GroupId::OnHold]);
        let rows = rows(&s, &[0, 1, 2], Grouping::Repository, &folded);
        assert_eq!(shown(&s, &rows), ["## api@github.com 1/0/1/0 folded", "## web@github.com 0/1/0/0", "web#3"]);
        let rows = super::rows(&s, &[1, 2], Grouping::Repository, &HashSet::new());
        assert_eq!(shown(&s, &rows), ["## web@github.com 0/1/0/0", "web#3", "## api@github.com 0/0/1/0", "api#2"]);
        assert_eq!(Counts::of(&s.prs, &[0, 1, 2]), Counts { now: 1, hand: 1, wait: 1, hold: 0 });
    }
}
