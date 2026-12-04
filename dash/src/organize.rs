//! Holds and lanes: the config's `hold` and `lanes`, edited in place. `gh pr-review hold`, `unhold` and `lane` make
//! their edits through `gh-pr-review-dash config-edit` (`run`), and the dashboard makes the same ones: one
//! implementation edits them, whoever asks.
//!
//! `hold` is a list of `{"pr": <key>, "note": <text>, "since": <day>}` (`note` and `since` optional), `lanes` a list of
//! `{"name": <name>, "prs": [<key>, …], "hold": {"note": <text>, "since": <day>}}` (`hold` optional), in my order. A key
//! is a PR's as `status` prints it, `host/owner/repo#N`; keys and lane names are compared in any case. A PR is in one
//! lane at most: moving it to a lane takes it out of the others, in the same edit.
//!
//! As `config_edit` does for every edit: under the file's lock, only the changed values replaced, the rest of the text
//! byte for byte. A changed list is written whole, one entry per line when the file is laid out on lines, each entry's
//! keys in a fixed order (`pr`, `note`, `since`; `name`, `prs`, `hold`), then any other key the entry had, kept. A
//! `hold` or `lanes` of another shape is refused, and the file left as it is.

use crate::config_edit::{self, lock, member_indent, read, root, set_member, target, write};
use serde_json::{Map, Value};
use std::path::Path;

/// One edit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    /// Puts PRs on hold; a note replaces the one a held PR has.
    Hold {
        prs: Vec<String>,
        note: Option<String>,
    },
    Unhold {
        prs: Vec<String>,
    },
    /// Moves PRs to a lane. A missing lane is made (last) with `create`, refused without: a lane picked from a list
    /// may have been renamed or deleted since, and the PRs would go to a new lane of its old name.
    LaneSet {
        lane: String,
        prs: Vec<String>,
        create: bool,
    },
    /// Takes PRs out of their lane.
    LaneUnset {
        prs: Vec<String>,
    },
    LaneNew {
        lane: String,
    },
    LaneRename {
        lane: String,
        to: String,
    },
    /// Deletes a lane: its PRs are in no lane.
    LaneDelete {
        lane: String,
    },
    /// Moves a lane to a position, 1 the first (past the end: the last).
    LaneMove {
        lane: String,
        position: usize,
    },
    LaneHold {
        lane: String,
        note: Option<String>,
    },
    LaneUnhold {
        lane: String,
    },
}

/// What an edit did: a line per PR or lane it touched, and whether it wrote the file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub lines: Vec<String>,
    pub changed: bool,
}

/// A PR's key as `status` prints it: `host/owner/repo#N`.
pub fn valid_key(key: &str) -> bool {
    let Some((path, n)) = key.rsplit_once('#') else { return false };
    let parts: Vec<&str> = path.split('/').collect();
    parts.len() == 3
        && parts.iter().all(|p| !p.is_empty() && !p.contains(char::is_whitespace))
        && !n.is_empty()
        && n.bytes().all(|b| b.is_ascii_digit())
}

/// A lane's name, trimmed: not empty, no control character.
pub fn lane_name(name: &str) -> Result<String, String> {
    let name = name.trim();
    if name.is_empty() || name.chars().any(char::is_control) {
        return Err(format!("a lane's name can't be {name:?}"));
    }
    Ok(name.to_string())
}

/// A lane as the config has it: its name, whether it is on hold, and the PRs its `prs` lists (open or not).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaneEntry {
    pub name: String,
    pub held: bool,
    pub prs: usize,
}

/// The config's lanes at `path`, in its order, read as `apply` reads them (none when the file is missing): what
/// `:lanes` lists, the file's truth rather than a status read before the last edit. For a worker: not on the keys'
/// thread.
pub fn lanes(path: &Path) -> Result<Vec<LaneEntry>, String> {
    lanes_at(path, &target(path)?)
}

/// `lanes`, `path` resolved to `target`.
fn lanes_at(path: &Path, target: &Path) -> Result<Vec<LaneEntry>, String> {
    let Some((_, obj)) = read(path, target)? else { return Ok(Vec::new()) };
    let lists = parse(&obj, path)?;
    Ok(lists
        .lanes
        .iter()
        .map(|l| LaneEntry {
            name: str_of(l, "name").unwrap_or_default().to_string(),
            held: l.get("hold").is_some_and(|h| !h.is_null()),
            prs: prs_of(l).len(),
        })
        .collect())
}

/// The config's holds and lanes, as the file has them.
struct Lists {
    hold: Vec<Map<String, Value>>,
    lanes: Vec<Map<String, Value>>,
}

/// Two PR keys are the same PR: in any case (ASCII, as keys are).
fn same(a: &str, b: &str) -> bool {
    a.eq_ignore_ascii_case(b)
}

/// Two lane names are the same lane: in any case, any script's letters, by Unicode's full case folding (`Équipe` is
/// `équipe`, `Straße` is `STRASSE` and `STRAẞE`).
fn same_name(a: &str, b: &str) -> bool {
    unicase::eq(a, b)
}

fn str_of<'a>(m: &'a Map<String, Value>, k: &str) -> Option<&'a str> {
    m.get(k).and_then(Value::as_str)
}

fn prs_of(lane: &Map<String, Value>) -> Vec<String> {
    lane.get("prs")
        .and_then(Value::as_array)
        .map_or_else(Vec::new, |a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
}

fn set_prs(lane: &mut Map<String, Value>, prs: Vec<String>) {
    lane.insert("prs".into(), Value::Array(prs.into_iter().map(Value::String).collect()));
}

fn optional_str(m: &Map<String, Value>, k: &str) -> bool {
    matches!(m.get(k), None | Some(Value::Null) | Some(Value::String(_)))
}

fn parse(obj: &Map<String, Value>, path: &Path) -> Result<Lists, String> {
    let file = path.display();
    let hold = match obj.get("hold") {
        None => Vec::new(),
        Some(Value::Array(items))
            if items.iter().all(|v| {
                v.as_object()
                    .is_some_and(|m| str_of(m, "pr").is_some() && optional_str(m, "note") && optional_str(m, "since"))
            }) =>
        {
            items.iter().filter_map(|v| v.as_object().cloned()).collect()
        }
        Some(_) => {
            return Err(format!(
                "the hold of {file} is not a list of {{\"pr\": <key>, \"note\": <text>, \"since\": <day>}}: it was left \
                 as it is"
            ));
        }
    };
    let lane_ok = |m: &Map<String, Value>| {
        str_of(m, "name").is_some()
            && match m.get("prs") {
                None => true,
                Some(Value::Array(a)) => a.iter().all(Value::is_string),
                Some(_) => false,
            }
            && match m.get("hold") {
                None | Some(Value::Null) => true,
                Some(Value::Object(h)) => optional_str(h, "note") && optional_str(h, "since"),
                Some(_) => false,
            }
    };
    let lanes = match obj.get("lanes") {
        None => Vec::new(),
        Some(Value::Array(items)) if items.iter().all(|v| v.as_object().is_some_and(lane_ok)) => {
            items.iter().filter_map(|v| v.as_object().cloned()).collect()
        }
        Some(_) => {
            return Err(format!(
                "the lanes of {file} are not a list of {{\"name\": <name>, \"prs\": [<key>, …]}}: it was left as it is"
            ));
        }
    };
    Ok(Lists { hold, lanes })
}

impl Lists {
    fn lane(&self, name: &str) -> Option<usize> {
        self.lanes.iter().position(|l| str_of(l, "name").is_some_and(|n| same_name(n, name)))
    }

    fn need_lane(&self, name: &str) -> Result<usize, String> {
        self.lane(name).ok_or_else(|| format!("no lane {name:?}"))
    }

    fn lane_name_at(&self, i: usize) -> String {
        str_of(&self.lanes[i], "name").unwrap_or_default().to_string()
    }

    /// The lane `key` is in: the first, as `status` reads them.
    fn lane_of(&self, key: &str) -> Option<usize> {
        self.lanes.iter().position(|l| prs_of(l).iter().any(|p| same(p, key)))
    }

    fn held(&self, key: &str) -> Option<usize> {
        self.hold.iter().position(|h| str_of(h, "pr").is_some_and(|p| same(p, key)))
    }

    /// Takes `key` out of every lane but `keep`; the names of the lanes it left.
    fn take_out(&mut self, key: &str, keep: Option<usize>) -> Vec<String> {
        let mut left = Vec::new();
        for (i, lane) in self.lanes.iter_mut().enumerate() {
            if Some(i) == keep {
                continue;
            }
            let prs = prs_of(lane);
            if prs.iter().any(|p| same(p, key)) {
                left.push(str_of(lane, "name").unwrap_or_default().to_string());
                set_prs(lane, prs.into_iter().filter(|p| !same(p, key)).collect());
            }
        }
        left
    }
}

/// `key: value`, the keys in `order` first, then the others in theirs.
fn inline(v: &Value, order: &[&str]) -> String {
    match v {
        Value::Object(m) if !m.is_empty() => {
            let first = order.iter().filter_map(|k| m.get(*k).map(|v| (*k, v)));
            let rest = m.iter().filter(|(k, _)| !order.contains(&k.as_str())).map(|(k, v)| (k.as_str(), v));
            let members: Vec<String> = first
                .chain(rest)
                .map(|(k, v)| format!("{}: {}", config_edit::string(k), inline(v, &["note", "since"])))
                .collect();
            format!("{{{}}}", members.join(", "))
        }
        Value::Array(a) => format!("[{}]", a.iter().map(|v| inline(v, order)).collect::<Vec<_>>().join(", ")),
        other => other.to_string(),
    }
}

/// A list as the file gets it: one entry per line indented past `indent`, or on one line without one.
fn list(items: &[Map<String, Value>], order: &[&str], indent: Option<&str>) -> String {
    let entries: Vec<String> = items.iter().map(|m| inline(&Value::Object(m.clone()), order)).collect();
    match indent {
        _ if entries.is_empty() => "[]".into(),
        None => format!("[{}]", entries.join(", ")),
        Some(ind) => {
            let lines: Vec<String> = entries.iter().map(|e| format!("{ind}  {e}")).collect();
            format!("[\n{}\n{ind}]", lines.join(",\n"))
        }
    }
}

/// Makes the edit on the config at `path` (made when missing), in one read and one write under the lock; nothing
/// written when nothing changes. `today` is the `since` of a new hold (`YYYY-MM-DD`). Keys and names are checked first:
/// an invalid one changes nothing.
pub fn apply(path: &Path, op: &Op, today: &str) -> Result<Outcome, String> {
    check_keys(op)?;
    let target = target(path)?;
    let _lock = lock(path, &target)?;
    apply_locked(path, &target, op, today)
}

/// `apply`, then the lanes as the file has them after it (made or refused), read under the same lock: what `:lanes`
/// lists next, no other edit in between and no second read on the dashboard's side.
pub fn apply_then_lanes(
    path: &Path,
    op: &Op,
    today: &str,
) -> (Result<Outcome, String>, Result<Vec<LaneEntry>, String>) {
    let locked = check_keys(op).and_then(|()| {
        let target = target(path)?;
        let lock = lock(path, &target)?;
        Ok((target, lock))
    });
    match locked {
        Ok((target, _lock)) => (apply_locked(path, &target, op, today), lanes_at(path, &target)),
        Err(e) => (Err(e), lanes(path)),
    }
}

fn check_keys(op: &Op) -> Result<(), String> {
    let keys = match op {
        Op::Hold { prs, .. } | Op::Unhold { prs } | Op::LaneSet { prs, .. } | Op::LaneUnset { prs } => prs.as_slice(),
        _ => &[],
    };
    match keys.iter().find(|k| !valid_key(k)) {
        Some(bad) => Err(format!("{bad:?} is not a PR key (host/owner/repo#N)")),
        None => Ok(()),
    }
}

/// `apply`'s edit, the lock held.
fn apply_locked(path: &Path, target: &Path, op: &Op, today: &str) -> Result<Outcome, String> {
    let (text, mut lists) = match read(path, target)? {
        Some((text, obj)) => {
            let lists = parse(&obj, path)?;
            (text, lists)
        }
        None => ("{\n}\n".to_string(), Lists { hold: Vec::new(), lanes: Vec::new() }),
    };
    let (lines, hold_changed, lanes_changed) = edit(&mut lists, op, today)?;
    if !hold_changed && !lanes_changed {
        return Ok(Outcome { lines, changed: false });
    }
    let mut text = text;
    for (key, changed, items, order) in [
        ("hold", hold_changed, &lists.hold, &["pr", "note", "since"][..]),
        ("lanes", lanes_changed, &lists.lanes, &["name", "prs", "hold"][..]),
    ] {
        if changed {
            let indent = member_indent(&text, root(&text), key)?;
            text = set_member(&text, root(&text), key, &list(items, order, indent.as_deref()))?;
        }
    }
    write(path, target, &text)?;
    Ok(Outcome { lines, changed: true })
}

/// The edit on the lists: its lines, and whether it changed `hold` and `lanes`.
fn edit(l: &mut Lists, op: &Op, today: &str) -> Result<(Vec<String>, bool, bool), String> {
    let mut lines = Vec::new();
    let (mut hold, mut lanes) = (false, false);
    match op {
        Op::Hold { prs, note } => {
            for key in prs {
                match l.held(key) {
                    Some(i) => match note {
                        Some(n) if str_of(&l.hold[i], "note") != Some(n.as_str()) => {
                            l.hold[i].insert("note".into(), Value::String(n.clone()));
                            lines.push(format!("On hold, with a new note: {key}"));
                            hold = true;
                        }
                        _ => lines.push(format!("Already on hold: {key}")),
                    },
                    None => {
                        let mut m = Map::new();
                        m.insert("pr".into(), Value::String(key.clone()));
                        if let Some(n) = note {
                            m.insert("note".into(), Value::String(n.clone()));
                        }
                        m.insert("since".into(), Value::String(today.to_string()));
                        l.hold.push(m);
                        lines.push(format!("On hold: {key}"));
                        hold = true;
                    }
                }
            }
        }
        Op::Unhold { prs } => {
            for key in prs {
                match l.held(key) {
                    Some(i) => {
                        l.hold.remove(i);
                        while let Some(j) = l.held(key) {
                            l.hold.remove(j);
                        }
                        lines.push(format!("Off hold: {key}"));
                        hold = true;
                    }
                    None => lines.push(format!("Not on hold: {key}")),
                }
                if let Some(i) = l.lane_of(key).filter(|&i| l.lanes[i].get("hold").is_some_and(|h| !h.is_null())) {
                    let name = l.lane_name_at(i);
                    lines.push(format!("Still on hold with its lane {name}: gh pr-review lane unhold {name:?}"));
                }
            }
        }
        Op::LaneSet { lane, prs, create } => {
            let name = lane_name(lane)?;
            let i = match l.lane(&name) {
                Some(i) => i,
                None if !create => return Err(format!("no lane {name}: it was renamed or deleted")),
                None => {
                    let mut m = Map::new();
                    m.insert("name".into(), Value::String(name.clone()));
                    m.insert("prs".into(), Value::Array(Vec::new()));
                    l.lanes.push(m);
                    lines.push(format!("Lane made: {name}"));
                    lanes = true;
                    l.lanes.len() - 1
                }
            };
            let name = l.lane_name_at(i);
            for key in prs {
                // A PR in two lanes (an edit by hand) leaves the others, wherever it is.
                let left = l.take_out(key, Some(i));
                let mut mine = prs_of(&l.lanes[i]);
                if mine.iter().any(|p| same(p, key)) {
                    lines.push(format!("Already in {name}: {key}"));
                    lanes |= !left.is_empty();
                } else {
                    mine.push(key.clone());
                    set_prs(&mut l.lanes[i], mine);
                    lines.push(match left.first() {
                        Some(from) => format!("{key}: {from} → {name}"),
                        None => format!("{key} → {name}"),
                    });
                    lanes = true;
                }
            }
        }
        Op::LaneUnset { prs } => {
            for key in prs {
                let left = l.take_out(key, None);
                match left.first() {
                    Some(from) => {
                        lines.push(format!("{key}: out of {from}"));
                        lanes = true;
                    }
                    None => lines.push(format!("In no lane: {key}")),
                }
            }
        }
        Op::LaneNew { lane } => {
            let name = lane_name(lane)?;
            match l.lane(&name) {
                Some(i) => lines.push(format!("Lane {} is there already", l.lane_name_at(i))),
                None => {
                    let mut m = Map::new();
                    m.insert("name".into(), Value::String(name.clone()));
                    m.insert("prs".into(), Value::Array(Vec::new()));
                    l.lanes.push(m);
                    lines.push(format!("Lane made: {name}"));
                    lanes = true;
                }
            }
        }
        Op::LaneRename { lane, to } => {
            let i = l.need_lane(lane)?;
            let to = lane_name(to)?;
            if l.lane(&to).is_some_and(|j| j != i) {
                return Err(format!("a lane {to:?} is there already"));
            }
            let from = l.lane_name_at(i);
            if from == to {
                lines.push(format!("Lane {from} keeps its name"));
            } else {
                l.lanes[i].insert("name".into(), Value::String(to.clone()));
                lines.push(format!("Lane {from} renamed {to}"));
                lanes = true;
            }
        }
        Op::LaneDelete { lane } => {
            let i = l.need_lane(lane)?;
            let n = prs_of(&l.lanes[i]).len();
            let name = l.lane_name_at(i);
            l.lanes.remove(i);
            let prs = if n == 1 { "1 PR".to_string() } else { format!("{n} PRs") };
            lines.push(format!("Lane {name} deleted ({prs} in no lane now)"));
            lanes = true;
        }
        Op::LaneMove { lane, position } => {
            let i = l.need_lane(lane)?;
            let to = position.saturating_sub(1).min(l.lanes.len() - 1);
            let name = l.lane_name_at(i);
            if to == i {
                lines.push(format!("Lane {name} is at position {} already", i + 1));
            } else {
                let m = l.lanes.remove(i);
                l.lanes.insert(to, m);
                lines.push(format!("Lane {name} moved to position {}", to + 1));
                lanes = true;
            }
        }
        Op::LaneHold { lane, note } => {
            let i = l.need_lane(lane)?;
            let name = l.lane_name_at(i);
            match l.lanes[i].get_mut("hold").and_then(Value::as_object_mut) {
                Some(h) => match note {
                    Some(n) if h.get("note").and_then(Value::as_str) != Some(n.as_str()) => {
                        h.insert("note".into(), Value::String(n.clone()));
                        lines.push(format!("Lane {name} on hold, with a new note"));
                        lanes = true;
                    }
                    _ => lines.push(format!("Lane {name} is on hold already")),
                },
                None => {
                    let mut h = Map::new();
                    if let Some(n) = note {
                        h.insert("note".into(), Value::String(n.clone()));
                    }
                    h.insert("since".into(), Value::String(today.to_string()));
                    l.lanes[i].insert("hold".into(), Value::Object(h));
                    lines.push(format!("Lane {name} on hold"));
                    lanes = true;
                }
            }
        }
        Op::LaneUnhold { lane } => {
            let i = l.need_lane(lane)?;
            let name = l.lane_name_at(i);
            if l.lanes[i].get("hold").is_some_and(|h| !h.is_null()) {
                l.lanes[i].remove("hold");
                lines.push(format!("Lane {name} off hold"));
                lanes = true;
            } else {
                lines.push(format!("Lane {name} is not on hold"));
            }
        }
    }
    Ok((lines, hold, lanes))
}

/// Today, `YYYY-MM-DD`, in UTC.
pub fn today() -> String {
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    day(secs as i64 / 86_400)
}

/// The day `days` after 1970-01-01, `YYYY-MM-DD` (civil from days, Howard Hinnant).
fn day(days: i64) -> String {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}")
}

pub const USAGE: &str = "\
Usage: gh-pr-review-dash config-edit <op> [--note <text>] [--since <YYYY-MM-DD>] <arg>...

Edits the config's hold and lanes, for gh pr-review hold, unhold and lane. <key>: host/owner/repo#N.
  hold <key>...                put PRs on hold (--note: a note, which replaces a held PR's)
  unhold <key>...              take PRs off hold
  lane-set <lane> <key>...     move PRs to the lane, made when missing
  lane-unset <key>...          take PRs out of their lane
  lane-new <lane>              make a lane
  lane-rename <lane> <name>    rename a lane
  lane-delete <lane>           delete a lane (its PRs go to no lane)
  lane-move <lane> <position>  move a lane (1: first)
  lane-hold <lane>             put a lane on hold (--note)
  lane-unhold <lane>           take a lane off hold
Exit status: 0 done (changed or not), 1 the config could not be read or written, or no such lane, 2 usage.
";

/// The op `argv` (after `config-edit`) names, and the day of a new hold; `Err` is a usage error.
pub fn parse_args(argv: &[String]) -> Result<(Op, String), String> {
    let mut note = None;
    let mut since = None;
    let mut rest = Vec::new();
    let mut it = argv.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--note" => note = Some(it.next().ok_or("--note needs a text")?.clone()),
            "--since" => {
                let d = it.next().ok_or("--since needs a day")?;
                let ok = d.len() == 10
                    && d.bytes()
                        .enumerate()
                        .all(|(i, b)| if i == 4 || i == 7 { b == b'-' } else { b.is_ascii_digit() });
                if !ok {
                    return Err(format!("--since: {d:?} is not YYYY-MM-DD"));
                }
                since = Some(d.clone());
            }
            "--" => rest.extend(it.by_ref().cloned()),
            _ => rest.push(a.clone()),
        }
    }
    let Some((op, args)) = rest.split_first() else { return Err("no op".into()) };
    let need = |n: usize, what: &str| {
        if args.len() < n { Err(format!("{op} needs {what}")) } else { Ok(()) }
    };
    let exact = |n: usize, what: &str| {
        if args.len() != n { Err(format!("{op} takes {what}")) } else { Ok(()) }
    };
    let noted = matches!(op.as_str(), "hold" | "lane-hold");
    if note.is_some() && !noted {
        return Err(format!("{op} takes no --note"));
    }
    let op = match op.as_str() {
        "hold" => need(1, "a PR key").map(|()| Op::Hold { prs: args.to_vec(), note }),
        "unhold" => need(1, "a PR key").map(|()| Op::Unhold { prs: args.to_vec() }),
        "lane-set" => need(2, "a lane and a PR key").map(|()| Op::LaneSet {
            lane: args[0].clone(),
            prs: args[1..].to_vec(),
            create: true,
        }),
        "lane-unset" => need(1, "a PR key").map(|()| Op::LaneUnset { prs: args.to_vec() }),
        "lane-new" => exact(1, "a lane").map(|()| Op::LaneNew { lane: args[0].clone() }),
        "lane-rename" => {
            exact(2, "a lane and its new name").map(|()| Op::LaneRename { lane: args[0].clone(), to: args[1].clone() })
        }
        "lane-delete" => exact(1, "a lane").map(|()| Op::LaneDelete { lane: args[0].clone() }),
        "lane-move" => exact(2, "a lane and a position").and_then(|()| {
            let position = args[1].parse::<usize>().ok().filter(|&p| p >= 1);
            let position = position.ok_or(format!("lane-move: {:?} is not a position (1, 2, …)", args[1]))?;
            Ok(Op::LaneMove { lane: args[0].clone(), position })
        }),
        "lane-hold" => exact(1, "a lane").map(|()| Op::LaneHold { lane: args[0].clone(), note }),
        "lane-unhold" => exact(1, "a lane").map(|()| Op::LaneUnhold { lane: args[0].clone() }),
        other => Err(format!("unknown op {other:?}")),
    }?;
    Ok((op, since.unwrap_or_else(today)))
}

/// Whether `argv` asks for the usage: `-h` or `--help` as an option, as `parse_args` reads them (before `--`, and not the
/// text of `--note` or `--since`).
fn wants_help(argv: &[String]) -> bool {
    let mut it = argv.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "-h" | "--help" => return true,
            "--note" | "--since" => {
                it.next();
            }
            "--" => return false,
            _ => {}
        }
    }
    false
}

/// `gh-pr-review-dash config-edit <argv>`: the edit, its lines on stdout; the exit status (see `USAGE`).
pub fn run(argv: &[String]) -> i32 {
    if wants_help(argv) {
        print!("{USAGE}");
        return 0;
    }
    let (op, since) = match parse_args(argv) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("Error: config-edit: {e}\n\n{USAGE}");
            return 2;
        }
    };
    let Some(path) = crate::config::config_path() else {
        eprintln!("Error: no config folder (HOME and XDG_CONFIG_HOME are not set)");
        return 1;
    };
    match apply(&path, &op, &since) {
        Ok(out) => {
            for line in out.lines {
                println!("{line}");
            }
            0
        }
        Err(e) => {
            eprintln!("Error: {e}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    struct Dir(PathBuf);

    impl Dir {
        fn new(name: &str) -> Dir {
            let d = std::env::temp_dir().join(format!("gprd-organize-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            Dir(d)
        }
        fn file(&self, text: Option<&str>) -> PathBuf {
            let p = self.0.join("config.json");
            if let Some(t) = text {
                std::fs::write(&p, t).unwrap();
            }
            p
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const A: &str = "github.com/acme/widgets#813";
    const B: &str = "ghe.example.com/core/api#41";

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    fn json(p: &Path) -> Value {
        serde_json::from_str(&std::fs::read_to_string(p).unwrap()).unwrap()
    }

    #[test]
    fn keys_and_names() {
        assert!(valid_key(A) && valid_key(B) && valid_key("ghe.example.com:8443/o/r#1"));
        for bad in ["acme/widgets#813", "github.com/acme/widgets", "github.com/acme/widgets#", "a/b/c#1x", "a/b c/d#1"]
        {
            assert!(!valid_key(bad), "{bad}");
        }
        assert_eq!(lane_name("  Storage v2 ").unwrap(), "Storage v2");
        assert!(lane_name("  ").is_err() && lane_name("a\nb").is_err());
    }

    #[test]
    fn a_new_file_on_lines() {
        let d = Dir::new("new");
        let p = d.file(None);
        let out =
            apply(&p, &Op::Hold { prs: s(&[A]), note: Some("after the migration".into()) }, "2026-12-04").unwrap();
        assert_eq!(out, Outcome { lines: s(&[&format!("On hold: {A}")]), changed: true });
        assert_eq!(
            std::fs::read_to_string(&p).unwrap(),
            format!(
                "{{\n  \"hold\": [\n    {{\"pr\": \"{A}\", \"note\": \"after the migration\", \"since\": \"2026-12-04\"}}\n  ]\n}}\n"
            )
        );
        apply(&p, &Op::LaneSet { lane: "Storage v2".into(), prs: s(&[A, B]), create: true }, "x").unwrap();
        assert_eq!(
            std::fs::read_to_string(&p).unwrap(),
            format!(
                "{{\n  \"hold\": [\n    {{\"pr\": \"{A}\", \"note\": \"after the migration\", \"since\": \"2026-12-04\"}}\n  ],\n  \
                 \"lanes\": [\n    {{\"name\": \"Storage v2\", \"prs\": [\"{A}\", \"{B}\"]}}\n  ]\n}}\n"
            )
        );
    }

    #[test]
    fn the_rest_of_the_file_stays_byte_for_byte() {
        let d = Dir::new("keep");
        let before = "{\n    \"roots\": [ \"~/repos\" ],\n    \"ignore\": [\"o/r\"],\n    \"lanes\": [{\"name\": \"Proxy\", \
                      \"prs\": [], \"color\": \"red\"}]\n}\n";
        let p = d.file(Some(before));
        apply(&p, &Op::LaneSet { lane: "proxy".into(), prs: s(&[A]), create: true }, "x").unwrap();
        let after = std::fs::read_to_string(&p).unwrap();
        assert_eq!(
            after,
            format!(
                "{{\n    \"roots\": [ \"~/repos\" ],\n    \"ignore\": [\"o/r\"],\n    \"lanes\": [\n      \
                 {{\"name\": \"Proxy\", \"prs\": [\"{A}\"], \"color\": \"red\"}}\n    ]\n}}\n"
            ),
            "a lane matched in any case, its other keys kept, the list indented as the file"
        );
        // On one line: the list stays on one line.
        let p = d.file(Some("{\"roots\": []}"));
        apply(&p, &Op::Hold { prs: s(&[A]), note: None }, "2026-12-04").unwrap();
        assert_eq!(
            std::fs::read_to_string(&p).unwrap(),
            format!("{{\"roots\": [], \"hold\": [{{\"pr\": \"{A}\", \"since\": \"2026-12-04\"}}]}}")
        );
    }

    /// A lane picked from a list (`create: false`) must still be there: a lane renamed or deleted since is not made
    /// again under its old name, and nothing is written.
    #[test]
    fn a_lane_set_without_create_needs_the_lane() {
        let d = Dir::new("set-no-create");
        let before = "{\"lanes\": [{\"name\": \"Proxy v2\", \"prs\": []}]}\n";
        let p = d.file(Some(before));
        let set = |lane: &str, create| apply(&p, &Op::LaneSet { lane: lane.into(), prs: s(&[A]), create }, "x");
        assert_eq!(set("Proxy", false), Err("no lane Proxy: it was renamed or deleted".into()));
        assert_eq!(std::fs::read_to_string(&p).unwrap(), before);
        assert!(set("proxy V2", false).unwrap().changed, "an existing lane, in any case");
        assert_eq!(set("Proxy", true).unwrap().lines, ["Lane made: Proxy", &format!("{A}: Proxy v2 → Proxy")]);
    }

    /// `lanes`: the config's lanes in its order, each with its hold and the number of its PRs; none without a file; a
    /// file `apply` would refuse, refused alike.
    #[test]
    fn lanes_reads_the_config() {
        let d = Dir::new("lanes-read");
        let p = d.file(None);
        assert_eq!(lanes(&p), Ok(Vec::new()));
        let p = d.file(Some(&format!(
            "{{\"lanes\": [{{\"name\": \"B\", \"prs\": [\"{A}\", \"{B}\"], \"hold\": {{\"note\": \"n\"}}}}, \
             {{\"name\": \"A\"}}, {{\"name\": \"C\", \"prs\": [], \"hold\": null}}]}}"
        )));
        let lane = |name: &str, held, prs| LaneEntry { name: name.into(), held, prs };
        assert_eq!(lanes(&p), Ok(vec![lane("B", true, 2), lane("A", false, 0), lane("C", false, 0)]));
        let p = d.file(Some("{\"lanes\": [{\"prs\": []}]}"));
        assert!(lanes(&p).unwrap_err().contains("are not a list of"));
    }

    /// `apply_then_lanes`: the edit, then the lanes as it left them; a refused edit, the lanes as they are; a key
    /// refused before the lock, the lanes read all the same.
    #[test]
    fn apply_then_lanes_reads_the_lanes_back() {
        let d = Dir::new("then-lanes");
        let p = d.file(Some("{\"lanes\": [{\"name\": \"a\", \"prs\": []}, {\"name\": \"b\", \"prs\": []}]}\n"));
        let names = |l: Result<Vec<LaneEntry>, String>| l.unwrap().into_iter().map(|l| l.name).collect::<Vec<_>>();
        let (out, l) = apply_then_lanes(&p, &Op::LaneMove { lane: "b".into(), position: 1 }, "x");
        assert!(out.unwrap().changed);
        assert_eq!(names(l), ["b", "a"]);
        let (out, l) = apply_then_lanes(&p, &Op::LaneRename { lane: "a".into(), to: "B".into() }, "x");
        assert!(out.is_err());
        assert_eq!(names(l), ["b", "a"]);
        let (out, l) = apply_then_lanes(&p, &Op::LaneSet { lane: "a".into(), prs: s(&["x"]), create: true }, "x");
        assert!(out.unwrap_err().contains("is not a PR key"));
        assert_eq!(names(l), ["b", "a"]);
    }

    #[test]
    fn hold_and_unhold() {
        let d = Dir::new("hold");
        let p = d.file(Some("{}"));
        let hold = |prs: &[&str], note: Option<&str>| {
            apply(&p, &Op::Hold { prs: s(prs), note: note.map(String::from) }, "2026-12-04").unwrap()
        };
        assert!(hold(&[A], None).changed);
        let again = hold(&[&A.to_uppercase()], None);
        assert_eq!((again.changed, again.lines[0].starts_with("Already on hold")), (false, true), "in any case");
        let noted = hold(&[A], Some("later"));
        assert_eq!((noted.changed, json(&p)["hold"][0]["note"].as_str()), (true, Some("later")));
        assert_eq!(json(&p)["hold"][0]["since"], "2026-12-04", "since stays the day it was put on hold");
        let off = apply(&p, &Op::Unhold { prs: s(&[A, B]) }, "x").unwrap();
        assert_eq!(off.lines, s(&[&format!("Off hold: {A}"), &format!("Not on hold: {B}")]));
        assert_eq!(json(&p)["hold"], serde_json::json!([]));
        assert!(!apply(&p, &Op::Unhold { prs: s(&[A]) }, "x").unwrap().changed);
    }

    #[test]
    fn one_lane_per_pr() {
        let d = Dir::new("lanes");
        let p = d.file(Some("{}"));
        let set = |lane: &str, prs: &[&str]| {
            apply(&p, &Op::LaneSet { lane: lane.into(), prs: s(prs), create: true }, "x").unwrap()
        };
        set("Storage", &[A, B]);
        let moved = set("Proxy", &[A]);
        assert_eq!(moved.lines, s(&["Lane made: Proxy", &format!("{A}: Storage → Proxy")]));
        assert_eq!(
            json(&p)["lanes"],
            serde_json::json!([{"name": "Storage", "prs": [B]}, {"name": "Proxy", "prs": [A]}])
        );
        let same = set("PROXY", &[&A.to_lowercase()]);
        assert_eq!((same.changed, same.lines.len()), (false, 1));
        let out = apply(&p, &Op::LaneUnset { prs: s(&[A, A]) }, "x").unwrap();
        assert_eq!(out.lines, s(&[&format!("{A}: out of Proxy"), &format!("In no lane: {A}")]));
    }

    #[test]
    fn a_lane_name_in_any_case_of_any_script() {
        let d = Dir::new("unicode");
        let p = d.file(Some("{}"));
        apply(&p, &Op::LaneNew { lane: "Équipe".into() }, "x").unwrap();
        apply(&p, &Op::LaneHold { lane: "ÉQUIPE".into(), note: None }, "x").unwrap();
        let out = apply(&p, &Op::LaneSet { lane: "équipe".into(), prs: s(&[A]), create: true }, "x").unwrap();
        assert!(out.lines.iter().all(|l| !l.starts_with("Lane made")), "{:?}", out.lines);
        assert_eq!(json(&p)["lanes"].as_array().unwrap().len(), 1);
        assert_eq!(json(&p)["lanes"][0]["name"], "Équipe");
        assert_eq!(json(&p)["lanes"][0]["prs"], serde_json::json!([A]));
        apply(&p, &Op::LaneNew { lane: "Straße".into() }, "x").unwrap();
        apply(&p, &Op::LaneHold { lane: "Straße".into(), note: None }, "x").unwrap();
        for (spelling, pr) in [("STRASSE", B), ("STRAẞE", A), ("strasse", B)] {
            let out = apply(&p, &Op::LaneSet { lane: spelling.into(), prs: s(&[pr]), create: true }, "x").unwrap();
            assert!(out.lines.iter().all(|l| !l.starts_with("Lane made")), "{spelling}: {:?}", out.lines);
        }
        assert_eq!(json(&p)["lanes"].as_array().unwrap().len(), 2);
        assert_eq!(json(&p)["lanes"][1]["name"], "Straße");
        assert_eq!(json(&p)["lanes"][1]["prs"], serde_json::json!([B, A]));
        assert!(json(&p)["lanes"][1]["hold"].is_object());
    }

    #[test]
    fn help_is_an_option_not_an_operand() {
        let v = |a: &[&str]| a.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert!(wants_help(&v(&["--help"])));
        assert!(wants_help(&v(&["hold", "-h"])));
        assert!(!wants_help(&v(&["--note", "--help", "hold", A])));
        assert!(!wants_help(&v(&["--", "lane-new", "--help"])));
        assert!(!wants_help(&v(&["--note", "x", "--", "lane-new", "-h"])));
        let (op, _) = parse_args(&v(&["--", "lane-new", "--help"])).unwrap();
        assert!(matches!(op, Op::LaneNew { ref lane } if lane == "--help"));
    }

    #[test]
    fn a_pr_in_two_lanes_by_hand_leaves_both() {
        let d = Dir::new("two");
        let p = d.file(Some(&format!(
            "{{\"lanes\": [{{\"name\": \"x\", \"prs\": [\"{A}\"]}}, {{\"name\": \"y\", \"prs\": [\"{A}\"]}}]}}"
        )));
        apply(&p, &Op::LaneSet { lane: "z".into(), prs: s(&[A]), create: true }, "x").unwrap();
        assert_eq!(
            json(&p)["lanes"],
            serde_json::json!([{"name": "x", "prs": []}, {"name": "y", "prs": []}, {"name": "z", "prs": [A]}])
        );
    }

    #[test]
    fn lanes_new_rename_move_delete_hold() {
        let d = Dir::new("manage");
        let p = d.file(Some("{}"));
        let run = |op: Op| apply(&p, &op, "2026-12-04");
        for lane in ["a", "b", "c"] {
            run(Op::LaneNew { lane: lane.into() }).unwrap();
        }
        assert!(!run(Op::LaneNew { lane: "A".into() }).unwrap().changed);
        assert!(run(Op::LaneRename { lane: "a".into(), to: "B".into() }).unwrap_err().contains("there already"));
        assert!(run(Op::LaneRename { lane: "a".into(), to: "A".into() }).unwrap().changed, "a new case is a new name");
        assert!(run(Op::LaneRename { lane: "nope".into(), to: "x".into() }).unwrap_err().contains("no lane"));
        assert_eq!(
            run(Op::LaneMove { lane: "c".into(), position: 1 }).unwrap().lines,
            s(&["Lane c moved to position 1"])
        );
        assert!(run(Op::LaneMove { lane: "A".into(), position: 99 }).unwrap().changed, "past the end: the last");
        let names = |v: Value| v["lanes"].as_array().unwrap().iter().map(|l| l["name"].clone()).collect::<Vec<_>>();
        assert_eq!(names(json(&p)), ["c", "b", "A"]);
        run(Op::LaneHold { lane: "b".into(), note: Some("Q1".into()) }).unwrap();
        assert_eq!(json(&p)["lanes"][1]["hold"], serde_json::json!({"note": "Q1", "since": "2026-12-04"}));
        assert!(!run(Op::LaneHold { lane: "b".into(), note: None }).unwrap().changed);
        run(Op::LaneSet { lane: "b".into(), prs: s(&[A]), create: true }).unwrap();
        let off = run(Op::Unhold { prs: s(&[A]) }).unwrap();
        assert_eq!(off.lines[1], "Still on hold with its lane b: gh pr-review lane unhold \"b\"");
        assert!(run(Op::LaneUnhold { lane: "b".into() }).unwrap().changed);
        assert!(json(&p)["lanes"][1].get("hold").is_none());
        assert_eq!(
            run(Op::LaneDelete { lane: "b".into() }).unwrap().lines,
            s(&["Lane b deleted (1 PR in no lane now)"])
        );
        assert_eq!(names(json(&p)), ["c", "A"]);
    }

    #[test]
    fn refuses_other_shapes_and_bad_keys() {
        let d = Dir::new("bad");
        for text in [
            "{\"hold\": [\"x\"]}",
            "{\"hold\": {}}",
            "{\"lanes\": [{\"prs\": []}]}",
            "{\"lanes\": [{\"name\": \"a\", \"prs\": [1]}]}",
            "[]",
        ] {
            let p = d.file(Some(text));
            let err = apply(&p, &Op::Hold { prs: s(&[A]), note: None }, "x").unwrap_err();
            assert!(err.contains("left as it is"), "{text}: {err}");
            assert_eq!(std::fs::read_to_string(&p).unwrap(), text);
        }
        let p = d.file(Some("{}"));
        assert!(
            apply(&p, &Op::Hold { prs: s(&["acme/widgets#1"]), note: None }, "x").unwrap_err().contains("not a PR key")
        );
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "{}");
    }

    #[test]
    fn one_edit_is_one_write_and_none_without_a_change() {
        let d = Dir::new("writes");
        let p = d.file(Some("{}"));
        let before = config_edit::writes();
        apply(&p, &Op::LaneSet { lane: "x".into(), prs: s(&[A, B]), create: true }, "x").unwrap();
        apply(&p, &Op::LaneSet { lane: "x".into(), prs: s(&[A]), create: true }, "x").unwrap();
        assert_eq!(config_edit::writes() - before, 1);
    }

    #[test]
    fn concurrent_edits_lose_nothing() {
        let d = Dir::new("race");
        let p = d.file(Some("{}"));
        let threads: Vec<_> = (0..4)
            .map(|t| {
                let p = p.clone();
                std::thread::spawn(move || {
                    for i in 0..10 {
                        let key = format!("github.com/o/r#{}", t * 100 + i);
                        let op = if t % 2 == 0 {
                            Op::Hold { prs: vec![key], note: None }
                        } else {
                            Op::LaneSet { lane: "x".into(), prs: vec![key], create: true }
                        };
                        apply(&p, &op, "2026-12-04").unwrap();
                    }
                })
            })
            .collect();
        threads.into_iter().for_each(|t| t.join().unwrap());
        let v = json(&p);
        assert_eq!((v["hold"].as_array().unwrap().len(), v["lanes"][0]["prs"].as_array().unwrap().len()), (20, 20));
    }

    #[test]
    fn args() {
        let p = |v: &[&str]| parse_args(&s(v));
        assert_eq!(
            p(&["hold", "--note", "later", A, "--since", "2026-01-02"]).unwrap(),
            (Op::Hold { prs: s(&[A]), note: Some("later".into()) }, "2026-01-02".into())
        );
        assert_eq!(
            p(&["lane-set", "--", "--odd name", A]).unwrap().0,
            Op::LaneSet { lane: "--odd name".into(), prs: s(&[A]), create: true }
        );
        assert_eq!(p(&["lane-move", "x", "2"]).unwrap().0, Op::LaneMove { lane: "x".into(), position: 2 });
        for bad in [
            &["lane-move", "x", "0"][..],
            &["lane-set", "x"],
            &["unhold", "--note", "n", A],
            &["nope"],
            &[],
            &["hold", A, "--since", "2026-1-2"],
            &["lane-new", "a", "b"],
        ] {
            assert!(p(bad).is_err(), "{bad:?}");
        }
        assert_eq!(day(0), "1970-01-01");
        assert_eq!(day(20_426), "2025-12-04");
        assert_eq!(day(-1), "1969-12-31");
        assert_eq!(today().len(), 10);
    }
}
