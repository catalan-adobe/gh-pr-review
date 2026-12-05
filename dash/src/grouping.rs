//! The list's groups: the PRs listed, grouped and ordered as the list shows them.
//!
//! By repository, the default view: one group per repository, the most urgent first (a NOW row, then HAND, then WAIT),
//! then the one with the latest update (of any of its PRs). The held PRs are in none of them: they are in ON HOLD,
//! last. Rows are ordered the same way in every group: NOW, HAND, WAIT, a superseded PR last, then the most recently
//! updated first.
//!
//! By lane (`v`): the lanes in the config's order, an empty one too (unless the filter hides PRs), then NO LANE, then
//! ON HOLD. A held lane is in ON HOLD as a whole: there, the held lanes come first, each a sub-header with its PRs
//! under it, then the PRs held on their own. Both views are the same rows grouped two ways: only the groups and their
//! order differ.

use crate::model::{Pr, PrRef, Stage, Status, parse_time};
use std::collections::{HashMap, HashSet};

/// How the list is grouped.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Grouping {
    #[default]
    Repository,
    Lane,
}

impl Grouping {
    /// The other view (`v`).
    pub fn toggled(self) -> Grouping {
        match self {
            Grouping::Repository => Grouping::Lane,
            Grouping::Lane => Grouping::Repository,
        }
    }

    /// The view's name, as the header line shows it.
    pub fn title(self) -> &'static str {
        match self {
            Grouping::Repository => "by repository",
            Grouping::Lane => "by lane",
        }
    }
}

/// A group of the list, as it is remembered (folds) and found again after a refresh.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum GroupId {
    /// A repository: `host` is the PR key's (`github.com`, or a GitHub Enterprise host).
    Repo { host: String, owner: String, repo: String },
    /// A lane not on hold, by its name in the config.
    Lane(String),
    /// The PRs in no lane, not on hold.
    NoLane,
    /// The PRs on hold, by themselves or through their lane (in the lane view: by themselves, under the held lanes).
    OnHold,
    /// In the lane view, a held lane: a sub-header of ON HOLD, with the PRs it holds.
    HeldLane(String),
}

impl GroupId {
    /// The PR's group in `grouping`.
    pub fn of(pr: &Pr, grouping: Grouping) -> GroupId {
        match (grouping, &pr.hold, &pr.lane) {
            (Grouping::Lane, Some(hold), _) => hold.lane.clone().map_or(GroupId::OnHold, GroupId::HeldLane),
            (Grouping::Repository, Some(_), _) => GroupId::OnHold,
            (Grouping::Lane, None, Some(lane)) => GroupId::Lane(lane.clone()),
            (Grouping::Lane, None, None) => GroupId::NoLane,
            (Grouping::Repository, None, _) => {
                let PrRef { host, owner, repo, .. } = pr.pr_ref();
                GroupId::Repo { host, owner, repo }
            }
        }
    }

    /// A lane's name, held or not.
    pub fn lane(&self) -> Option<&str> {
        match self {
            GroupId::Lane(name) | GroupId::HeldLane(name) => Some(name),
            _ => None,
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

impl Head {
    /// Whether the cursor stops on the header: a folded group's (its PRs are not listed), and a lane's, which `H` holds
    /// or takes off hold.
    pub fn selectable(&self) -> bool {
        self.folded || self.id.lane().is_some()
    }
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
    for members in groups.values_mut() {
        members.sort_by(|a, b| row_order(&prs[*a]).cmp(&row_order(&prs[*b])));
    }
    let mut rows = Vec::with_capacity(listed.len() + groups.len());
    match grouping {
        Grouping::Repository => by_repository(&mut rows, prs, groups, folded),
        // Every PR listed: an empty lane is empty, and shows as such; a filter hides the lanes it leaves empty.
        Grouping::Lane => by_lane(&mut rows, status, groups, folded, listed.len() >= prs.len()),
    }
    rows
}

/// Pushes a group's header, and its rows unless it is folded.
fn push(rows: &mut Vec<ListRow>, prs: &[Pr], id: GroupId, members: Vec<usize>, folded: &HashSet<GroupId>) {
    let is_folded = folded.contains(&id);
    rows.push(ListRow::Header(Head { counts: Counts::of(prs, &members), folded: is_folded, id }));
    if !is_folded {
        rows.extend(members.into_iter().map(ListRow::Pr));
    }
}

/// The repositories by `group_order` (the most urgent first, then the latest update), then ON HOLD.
fn by_repository(rows: &mut Vec<ListRow>, prs: &[Pr], groups: HashMap<GroupId, Vec<usize>>, folded: &HashSet<GroupId>) {
    let mut groups: Vec<(GroupId, Vec<usize>)> = groups.into_iter().collect();
    groups.sort_by_cached_key(|(id, rows)| {
        let members: Vec<&Pr> = rows.iter().map(|i| &prs[*i]).collect();
        (group_order(id, &members), id.clone())
    });
    for (id, members) in groups {
        push(rows, prs, id, members, folded);
    }
}

/// The lanes in the config's order (then any lane a PR names that the config does not, by name), NO LANE, and ON HOLD:
/// the held lanes, each a sub-header, then the PRs held on their own. `all`: every PR is listed, so that an empty group
/// shows (a lane, NO LANE, a held lane).
fn by_lane(
    rows: &mut Vec<ListRow>,
    status: &Status,
    mut groups: HashMap<GroupId, Vec<usize>>,
    folded: &HashSet<GroupId>,
    all: bool,
) {
    let prs = &status.prs;
    let lanes = status.lanes.as_deref().unwrap_or_default();
    let config = |held: bool| lanes.iter().filter(move |l| l.hold.is_some() == held).map(|l| l.name.clone());
    // The lanes the config does not have (as held, or not), in name order.
    let others = |groups: &HashMap<GroupId, Vec<usize>>, held: bool| {
        let mut names: Vec<String> = groups
            .keys()
            .filter_map(|id| match id {
                GroupId::HeldLane(n) if held => Some(n.clone()),
                GroupId::Lane(n) if !held => Some(n.clone()),
                _ => None,
            })
            .filter(|n| !lanes.iter().any(|l| l.name == *n && l.hold.is_some() == held))
            .collect();
        names.sort();
        names
    };
    let open: Vec<String> = config(false).chain(others(&groups, false)).collect();
    let held: Vec<String> = config(true).chain(others(&groups, true)).collect();
    for id in open.into_iter().map(GroupId::Lane).chain([GroupId::NoLane]) {
        let members = groups.remove(&id).unwrap_or_default();
        if all || !members.is_empty() {
            push(rows, prs, id, members, folded);
        }
    }
    let held: Vec<(GroupId, Vec<usize>)> = held
        .into_iter()
        .map(GroupId::HeldLane)
        .map(|id| {
            let members = groups.remove(&id).unwrap_or_default();
            (id, members)
        })
        .filter(|(_, members)| all || !members.is_empty())
        .collect();
    let own = groups.remove(&GroupId::OnHold).unwrap_or_default();
    if held.is_empty() && own.is_empty() {
        return;
    }
    let mut counts = Counts::of(prs, &own);
    for (_, members) in &held {
        counts.hold += Counts::of(prs, members).hold;
    }
    let is_folded = folded.contains(&GroupId::OnHold);
    rows.push(ListRow::Header(Head { id: GroupId::OnHold, counts, folded: is_folded }));
    if is_folded {
        return;
    }
    for (id, members) in held {
        push(rows, prs, id, members, folded);
    }
    rows.extend(own.into_iter().map(ListRow::Pr));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::parse_status;

    /// PRs as `(key, stage, updated, extra)`: `extra` is JSON fields of the PR (a hold, a superseding PR).
    fn status(prs: &[(&str, &str, &str, &str)]) -> Status {
        with_lanes(prs, "[]")
    }

    /// The same, with the config's `lanes` (JSON).
    fn with_lanes(prs: &[(&str, &str, &str, &str)], lanes: &str) -> Status {
        let prs: Vec<String> = prs
            .iter()
            .map(|(key, stage, updated, extra)| {
                format!(
                    r#"{{"key":"{key}","updated_at":"2026-12-0{updated}T10:00:00Z","next":{{"stage":"{stage}","text":"x"}}{extra}}}"#
                )
            })
            .collect();
        parse_status(&format!(r#"{{"schema":1,"lanes":{lanes},"prs":[{}]}}"#, prs.join(","))).unwrap()
    }

    fn shown(status: &Status, rows: &[ListRow]) -> Vec<String> {
        rows.iter()
            .map(|r| match r {
                ListRow::Header(h) => {
                    let name = match &h.id {
                        GroupId::Repo { host, repo, .. } => format!("{repo}@{host}"),
                        GroupId::Lane(name) => format!("lane {name}"),
                        GroupId::NoLane => "NO LANE".into(),
                        GroupId::OnHold => "ON HOLD".into(),
                        GroupId::HeldLane(name) => format!("  held {name}"),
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

    /// The lane view's fixture: lanes B, A (empty), H1 (held), C, H2 (held, empty) in this order; a lane no config
    /// names (Zed); PRs in no lane; one held on its own, one held while in B (its own hold wins), one held through H1.
    fn lanes() -> Status {
        let own = r#","hold":{"note":"later","since":"2026-12-01","lane":null}"#;
        let h1 = r#","lane":"H1","hold":{"note":"Q1","since":"2026-11-20","lane":"H1"}"#;
        with_lanes(
            &[
                ("github.com/o/api#1", "now", "1", r#","lane":"B""#),
                ("github.com/o/web#2", "wait", "2", r#","lane":"B""#),
                ("github.com/o/api#3", "hand", "3", r#","lane":"C""#),
                ("github.com/o/web#4", "wait", "4", ""),
                ("github.com/o/api#5", "now", "5", ""),
                ("github.com/o/web#6", "now", "6", own),
                ("github.com/o/api#7", "wait", "7", h1),
                ("github.com/o/web#8", "hand", "8", r#","lane":"Zed""#),
                ("github.com/o/api#9", "wait", "9", &format!(r#","lane":"B"{own}"#)),
            ],
            r#"[{"name":"B","hold":null},{"name":"A","hold":null},
                {"name":"H1","hold":{"note":"Q1","since":"2026-11-20"}},{"name":"C","hold":null},
                {"name":"H2","hold":{"note":null,"since":"2026-11-21"}}]"#,
        )
    }

    /// The lanes in the config's order, an empty one too, a lane the config does not name after them; NO LANE; ON HOLD
    /// last, with the held lanes first (an empty one too), each a sub-header, then the PRs held on their own. A held PR
    /// is in ON HOLD only; rows in a group as in the repository view.
    #[test]
    fn lanes_in_the_configs_order_then_no_lane_then_on_hold() {
        let s = lanes();
        let rows = rows(&s, &all(&s), Grouping::Lane, &HashSet::new());
        assert_eq!(
            shown(&s, &rows),
            [
                "## lane B 1/0/1/0",
                "api#1",
                "web#2",
                "## lane A 0/0/0/0",
                "## lane C 0/1/0/0",
                "api#3",
                "## lane Zed 0/1/0/0",
                "web#8",
                "## NO LANE 1/0/1/0",
                "api#5",
                "web#4",
                "## ON HOLD 0/0/0/3",
                "##   held H1 0/0/0/1",
                "api#7",
                "##   held H2 0/0/0/0",
                "web#6",
                "api#9",
            ]
        );
        // The lane headers stop the cursor, folded or not; NO LANE and ON HOLD only when folded.
        let selectable: Vec<bool> =
            rows.iter().filter_map(|r| if let ListRow::Header(h) = r { Some(h.selectable()) } else { None }).collect();
        assert_eq!(selectable, [true, true, true, true, false, false, true, true]);
    }

    /// A filter that hides PRs hides the groups it leaves empty: lanes, NO LANE, held lanes, and ON HOLD.
    #[test]
    fn a_filter_hides_the_empty_lanes() {
        let s = lanes();
        let rows = rows(&s, &[2, 6], Grouping::Lane, &HashSet::new());
        assert_eq!(
            shown(&s, &rows),
            ["## lane C 0/1/0/0", "api#3", "## ON HOLD 0/0/0/1", "##   held H1 0/0/0/1", "api#7"]
        );
        let rows = super::rows(&s, &[0], Grouping::Lane, &HashSet::new());
        assert_eq!(shown(&s, &rows), ["## lane B 1/0/0/0", "api#1"]);
    }

    /// Folds in the lane view: a lane keeps its header and counts; a held lane its sub-header; ON HOLD folded hides the
    /// held lanes too, and still counts their PRs.
    #[test]
    fn folds_in_the_lane_view() {
        let s = lanes();
        let folded = HashSet::from([GroupId::Lane("B".into()), GroupId::HeldLane("H1".into())]);
        let rows = rows(&s, &all(&s), Grouping::Lane, &folded);
        let shown = shown(&s, &rows);
        assert_eq!(shown[..2], ["## lane B 1/0/1/0 folded", "## lane A 0/0/0/0"]);
        assert_eq!(shown[shown.len() - 4..], ["##   held H1 0/0/0/1 folded", "##   held H2 0/0/0/0", "web#6", "api#9"]);
        let folded = HashSet::from([GroupId::OnHold, GroupId::HeldLane("H1".into())]);
        let rows = super::rows(&s, &all(&s), Grouping::Lane, &folded);
        assert_eq!(super::tests::shown(&s, &rows).last().unwrap(), "## ON HOLD 0/0/0/3 folded");
    }

    /// A PR's group in each view.
    #[test]
    fn a_prs_group() {
        let s = lanes();
        let of = |i: usize| GroupId::of(&s.prs[i], Grouping::Lane);
        assert_eq!(
            [of(0), of(3), of(5), of(6), of(8)],
            [
                GroupId::Lane("B".into()),
                GroupId::NoLane,
                GroupId::OnHold,
                GroupId::HeldLane("H1".into()),
                GroupId::OnHold
            ]
        );
        assert_eq!(GroupId::of(&s.prs[6], Grouping::Repository), GroupId::OnHold);
    }
}
