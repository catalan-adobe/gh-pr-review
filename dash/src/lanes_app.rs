//! The app's side of lanes: `L` moves the selected PR to a lane, picked in a fuzzy list of the lanes, "No lane" (out of
//! its lane) or "New lane…" (a name, then the move); `:lanes` lists the lanes in the config's order to rename, delete
//! (its PRs go to NO LANE, after a confirm), move up or down, or make one. Each edit is the one `gh pr-review lane`
//! makes (`organize::apply`), run in a worker through `App::organize`, and the status is read again after a change.

use crate::app::{App, Mode};
use crate::model::{Lane, Pr};
use crate::organize::Op;
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nucleo_matcher::Utf32Str;
use nucleo_matcher::pattern::{CaseMatching, Normalization, Pattern};

/// One of `L`'s choices.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LaneChoice {
    Lane(String),
    NoLane,
    NewLane,
}

/// `L`'s picker: the PR to move, the query typed, the selected choice, and once "New lane…" is chosen, its name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanePick {
    pub key: String,
    pub query: String,
    pub selected: usize,
    pub naming: Option<String>,
}

/// What `:lanes` asks for on the selected lane: a new name, a new lane's name, or the confirm of a delete.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LanesInput {
    Rename { lane: String, name: String },
    New { name: String },
    Delete { lane: String },
}

/// `:lanes`' list: the lanes as its edits leave them, the selected one, and what is asked about it. Its edits are
/// applied to `order` as they are asked for, so that the next one starts from them (a second `J` moves the same lane one
/// more), not from a status read before them; `order` is the status' again once every edit is answered and read.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LanesEdit {
    pub order: Vec<String>,
    pub selected: usize,
    pub input: Option<LanesInput>,
}

impl LanesEdit {
    /// The edit `op`, on the lanes' names as the config will have them.
    fn apply(&mut self, op: &Op) {
        let at = |order: &[String], lane: &str| order.iter().position(|n| unicase::eq(n.as_str(), lane));
        match op {
            Op::LaneMove { lane, position } => {
                if let Some(i) = at(&self.order, lane) {
                    let name = self.order.remove(i);
                    let to = position.saturating_sub(1).min(self.order.len());
                    self.order.insert(to, name);
                }
            }
            Op::LaneRename { lane, to } => {
                if let Some(i) = at(&self.order, lane) {
                    self.order[i] = to.clone();
                }
            }
            Op::LaneDelete { lane } => {
                if let Some(i) = at(&self.order, lane) {
                    self.order.remove(i);
                }
            }
            Op::LaneNew { lane } if at(&self.order, lane).is_none() => self.order.push(lane.clone()),
            _ => {}
        }
        self.selected = self.selected.min(self.order.len().saturating_sub(1));
    }
}

/// The keys of a one-line input: type, backspace, ctrl+u clears. Whether it took the key.
fn edit_line(text: &mut String, ev: &KeyEvent) -> bool {
    let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
    match ev.code {
        KeyCode::Char('u') if ctrl => text.clear(),
        KeyCode::Backspace => {
            text.pop();
        }
        KeyCode::Char(c) if !ctrl && !c.is_control() => text.push(c),
        _ => return false,
    }
    true
}

/// A move of a list's cursor: +1, -1, or none.
fn cursor_move(ev: &KeyEvent, letters: bool) -> Option<isize> {
    let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
    match ev.code {
        KeyCode::Down | KeyCode::Tab => Some(1),
        KeyCode::Up | KeyCode::BackTab => Some(-1),
        KeyCode::Char('n') if ctrl => Some(1),
        KeyCode::Char('p') if ctrl => Some(-1),
        KeyCode::Char('j') if letters => Some(1),
        KeyCode::Char('k') if letters => Some(-1),
        _ => None,
    }
}

fn moved(cur: usize, delta: isize, len: usize) -> usize {
    (cur as isize + delta).clamp(0, len.saturating_sub(1) as isize) as usize
}

impl App {
    /// The config's lanes, in its order (none from an older CLI).
    fn lanes(&self) -> &[Lane] {
        self.status.as_ref().and_then(|s| s.lanes.as_deref()).unwrap_or_default()
    }

    /// The config's lanes' names, in its order.
    pub fn lane_names(&self) -> Vec<String> {
        self.lanes().iter().map(|l| l.name.clone()).collect()
    }

    /// Whether the config's lane `name` is on hold.
    pub fn lane_held(&self, name: &str) -> bool {
        self.lanes().iter().any(|l| l.name == name && l.hold.is_some())
    }

    /// The PRs listed in the lane `name`.
    pub fn lane_prs(&self, name: &str) -> usize {
        let in_lane = |pr: &&Pr| pr.lane.as_deref().is_some_and(|l| unicase::eq(l, name));
        self.status.as_ref().map_or(0, |s| s.prs.iter().filter(in_lane).count())
    }

    /// `L` on the selected PR: the picker.
    pub(crate) fn lane_key(&mut self) {
        let Some(key) = self.selected_pr().map(|pr| pr.key.clone()) else {
            self.info("L moves the selected PR to a lane");
            return;
        };
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        // With fixtures, nothing would be saved (`organize`): the picker does not open.
        if self.fixtures {
            self.warn(crate::organize_app::FIXTURES);
            return;
        }
        // An older CLI lists no lanes: a lane set now would neither show nor be undone here.
        if !self.holds_supported() {
            self.warn("This gh pr-review lists no lanes: update it (gh extension upgrade pr-review), then L moves PRs");
            return;
        }
        self.lane_pick = Some(LanePick { key, query: String::new(), selected: 0, naming: None });
        self.mode = Mode::LanePick;
    }

    /// The picker's choices for its query: the lanes, the best match first (all, in the config's order, without a
    /// query), then "No lane" and "New lane…".
    pub fn lane_choices(&mut self) -> Vec<LaneChoice> {
        let names = self.lane_names();
        let query = self.lane_pick.as_ref().map(|p| p.query.trim().to_string()).unwrap_or_default();
        let lanes: Vec<String> = if query.is_empty() {
            names
        } else {
            let pattern = Pattern::parse(&query, CaseMatching::Ignore, Normalization::Smart);
            let mut buf = Vec::new();
            let mut scored: Vec<(u32, usize, String)> = names
                .into_iter()
                .enumerate()
                .filter_map(|(i, n)| pattern.score(Utf32Str::new(&n, &mut buf), &mut self.matcher).map(|s| (s, i, n)))
                .collect();
            scored.sort_by(|x, y| y.0.cmp(&x.0).then(x.1.cmp(&y.1)));
            scored.into_iter().map(|s| s.2).collect()
        };
        let mut out: Vec<LaneChoice> = lanes.into_iter().map(LaneChoice::Lane).collect();
        out.extend([LaneChoice::NoLane, LaneChoice::NewLane]);
        out
    }

    /// The picker's keys: type to match, move, enter chooses, esc closes. Naming a new lane: type, enter makes it and
    /// moves the PR there, esc goes back to the list.
    pub(crate) fn lane_pick_key(&mut self, ev: KeyEvent) {
        let choices = self.lane_choices();
        let Some(pick) = self.lane_pick.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        if let Some(name) = pick.naming.as_mut() {
            match ev.code {
                KeyCode::Esc => pick.naming = None,
                KeyCode::Enter if !name.trim().is_empty() => {
                    let (lane, prs) = (name.trim().to_string(), vec![pick.key.clone()]);
                    self.close_lane_pick();
                    self.organize(Op::LaneSet { lane, prs });
                }
                _ => {
                    edit_line(name, &ev);
                }
            }
            return;
        }
        if let Some(delta) = cursor_move(&ev, false) {
            pick.selected = moved(pick.selected, delta, choices.len());
            return;
        }
        match ev.code {
            KeyCode::Esc => self.close_lane_pick(),
            KeyCode::Enter => {
                let prs = vec![pick.key.clone()];
                match choices.get(pick.selected).cloned() {
                    Some(LaneChoice::Lane(lane)) => {
                        self.close_lane_pick();
                        self.organize(Op::LaneSet { lane, prs });
                    }
                    Some(LaneChoice::NoLane) => {
                        self.close_lane_pick();
                        self.organize(Op::LaneUnset { prs });
                    }
                    Some(LaneChoice::NewLane) => pick.naming = Some(pick.query.trim().to_string()),
                    None => {}
                }
            }
            _ => {
                if edit_line(&mut pick.query, &ev) {
                    pick.selected = 0;
                }
            }
        }
    }

    fn close_lane_pick(&mut self) {
        self.lane_pick = None;
        self.mode = Mode::Normal;
    }

    /// `:lanes`: the list of the lanes.
    pub(crate) fn open_lanes(&mut self) {
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        if self.fixtures {
            self.warn(crate::organize_app::FIXTURES);
            return;
        }
        if !self.holds_supported() {
            self.warn(
                "This gh pr-review lists no lanes: update it (gh extension upgrade pr-review), then :lanes edits",
            );
            return;
        }
        self.lanes_edit = Some(LanesEdit { order: self.lane_names(), ..LanesEdit::default() });
        self.mode = Mode::Lanes;
    }

    /// `:lanes`' keys: move (j/k), K/J (or shift+↑/↓) move the lane up or down, r or enter renames, d deletes (a
    /// confirm), n makes one, esc closes. A name's input: type, enter saves, esc cancels; the delete's confirm: y or
    /// enter deletes, n or esc keeps it.
    pub(crate) fn lanes_key(&mut self, ev: KeyEvent) {
        let Some(edit) = self.lanes_edit.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        let names = edit.order.clone();
        edit.selected = edit.selected.min(names.len().saturating_sub(1));
        let op = match edit.input.as_mut() {
            Some(LanesInput::Delete { lane }) => match ev.code {
                KeyCode::Char('y') | KeyCode::Enter => Some(Op::LaneDelete { lane: lane.clone() }),
                KeyCode::Char('n') | KeyCode::Esc => {
                    edit.input = None;
                    None
                }
                _ => None,
            },
            Some(LanesInput::Rename { name, .. } | LanesInput::New { name }) => match ev.code {
                KeyCode::Esc => {
                    edit.input = None;
                    None
                }
                KeyCode::Enter if !name.trim().is_empty() => match edit.input.take() {
                    Some(LanesInput::Rename { lane, name }) => Some(Op::LaneRename { lane, to: name.trim().into() }),
                    Some(LanesInput::New { name }) => Some(Op::LaneNew { lane: name.trim().into() }),
                    _ => None,
                },
                _ => {
                    edit_line(name, &ev);
                    None
                }
            },
            None => {
                let shift = ev.modifiers.contains(KeyModifiers::SHIFT);
                let lane = names.get(edit.selected).cloned();
                let up = matches!(ev.code, KeyCode::Char('K')) || (shift && ev.code == KeyCode::Up);
                let down = matches!(ev.code, KeyCode::Char('J')) || (shift && ev.code == KeyCode::Down);
                match (ev.code, lane) {
                    (KeyCode::Esc | KeyCode::Char('q'), _) => {
                        self.lanes_edit = None;
                        self.mode = Mode::Normal;
                        return;
                    }
                    (KeyCode::Char('n'), _) => {
                        edit.input = Some(LanesInput::New { name: String::new() });
                        None
                    }
                    // Up: from position `selected + 1` to `selected`; down: to `selected + 2`.
                    (_, Some(lane)) if up && edit.selected > 0 => {
                        edit.selected -= 1;
                        Some(Op::LaneMove { lane, position: edit.selected + 1 })
                    }
                    (_, Some(lane)) if down && edit.selected + 1 < names.len() => {
                        edit.selected += 1;
                        Some(Op::LaneMove { lane, position: edit.selected + 1 })
                    }
                    _ if up || down => None,
                    (KeyCode::Char('r') | KeyCode::Enter, Some(lane)) => {
                        edit.input = Some(LanesInput::Rename { name: lane.clone(), lane });
                        None
                    }
                    (KeyCode::Char('d'), Some(lane)) => {
                        edit.input = Some(LanesInput::Delete { lane });
                        None
                    }
                    _ => {
                        if let Some(delta) = cursor_move(&ev, true) {
                            edit.selected = moved(edit.selected, delta, names.len());
                        }
                        None
                    }
                }
            }
        };
        if let Some(op) = op {
            if let Some(edit) = self.lanes_edit.as_mut() {
                edit.input = None;
                edit.apply(&op);
            }
            self.organize(op);
        }
    }

    /// `:lanes`' order, the status' again once no edit waits for its answer nor for the status read after it (an edit
    /// that failed included); the same lane selected.
    pub(crate) fn sync_lanes_edit(&mut self) {
        if !self.organizing.is_empty() || self.refreshing {
            return;
        }
        let names = self.lane_names();
        let Some(edit) = self.lanes_edit.as_mut() else { return };
        let selected = edit.order.get(edit.selected).cloned();
        edit.selected = selected
            .and_then(|s| names.iter().position(|n| *n == s))
            .unwrap_or(edit.selected)
            .min(names.len().saturating_sub(1));
        edit.order = names;
    }
}
