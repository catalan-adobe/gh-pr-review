//! The app's side of lanes: `L` moves the selected PR to a lane, picked in a fuzzy list of the lanes, "No lane" (out of
//! its lane) or "New lane…" (a name, then the move); `:lanes` lists the lanes in the config's order to rename, delete
//! (its PRs go to NO LANE, after a confirm), move up or down, or make one. Each edit is the one `gh pr-review lane`
//! makes (`organize::apply`), run in a worker through `App::organize`, one at a time, and the status is read again after
//! a change; `:lanes`' list is the config file's, read by a worker when it opens (`organize::lanes`) and read back with
//! each edit's answer (`organize::apply_then_lanes`): the keys never read the file.

use crate::app::{App, Effect, Mode};
use crate::model::{Lane, Pr};
use crate::organize::{LaneEntry, Op};
use crate::organize_app::LanesRead;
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

/// `L`'s picker: the PR to move, the query typed, the selected choice, and once "New lane…" is chosen, its name. The
/// lanes and the PR's lane are the status' when it opened: a refresh meanwhile changes neither the choices shown nor
/// the one enter takes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanePick {
    pub key: String,
    pub query: String,
    pub selected: usize,
    pub naming: Option<String>,
    /// The lanes' names, and whether each is on hold.
    pub lanes: Vec<(String, bool)>,
    pub current: Option<String>,
}

impl LanePick {
    /// Whether the lane `name` was on hold when the picker opened.
    pub fn held(&self, name: &str) -> bool {
        self.lanes.iter().any(|(n, held)| n == name && *held)
    }
}

/// What `:lanes` asks for on the selected lane: a new name, a new lane's name, or the confirm of a delete.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LanesInput {
    Rename { lane: String, name: String },
    New { name: String },
    Delete { lane: String },
}

/// `:lanes`' list: the config's lanes as the file has them (`organize::lanes`), read by a worker when it opens and read
/// back with each edit's answer (done or not), the selected one, and what is asked about it. One edit at a time: while
/// one waits for its answer (`App::saving`), the list waits for its read (`reading`), or the list may not be the file's
/// (`stale`), the keys that edit are ignored; the next edit starts from the file the last answer left.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LanesEdit {
    pub lanes: Vec<LaneEntry>,
    pub selected: usize,
    pub input: Option<LanesInput>,
    /// The worker's read the list opens with: its answer for this list only, not for one closed meanwhile.
    pub reading: Option<u64>,
    /// The read waits to be sent: the list opened while an edit was saved, read once it is answered, so that the read
    /// sees the file after it.
    pub read_deferred: bool,
    /// Why the list may not be the file's: an edit's read back failed. No edit until it is read again (`:lanes`).
    pub stale: Option<String>,
    /// The cursor moved since the last edit was asked for: a lane it makes is not selected then.
    pub moved_since_asked: bool,
}

impl LanesEdit {
    fn names(&self) -> Vec<String> {
        self.lanes.iter().map(|l| l.name.clone()).collect()
    }

    /// The cursor moved by `delta`, if it can.
    fn move_cursor(&mut self, delta: isize) {
        let to = moved(self.selected, delta, self.lanes.len());
        self.moved_since_asked |= to != self.selected;
        self.selected = to;
    }

    fn selected_name(&self) -> Option<String> {
        self.lanes.get(self.selected).map(|l| l.name.clone())
    }

    /// The lanes read again: the lane `name` selected (in any case) when it is there, else the same row.
    fn reload(&mut self, lanes: Vec<LaneEntry>, name: Option<&str>) {
        let found = name.and_then(|n| lanes.iter().position(|l| unicase::eq(l.name.as_str(), n)));
        self.selected = found.unwrap_or(self.selected).min(lanes.len().saturating_sub(1));
        self.lanes = lanes;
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
        if self.saving() {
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
        let current = self.selected_pr().and_then(|pr| pr.lane.clone());
        let lanes = self.lanes().iter().map(|l| (l.name.clone(), l.hold.is_some())).collect();
        self.lane_pick = Some(LanePick { key, query: String::new(), selected: 0, naming: None, lanes, current });
        self.mode = Mode::LanePick;
    }

    /// The picker's choices for its query: its lanes, the best match first (all, in the config's order, without a
    /// query), then "No lane" and "New lane…".
    pub fn lane_choices(&mut self) -> Vec<LaneChoice> {
        let Some(pick) = self.lane_pick.as_ref() else { return Vec::new() };
        let names: Vec<String> = pick.lanes.iter().map(|(n, _)| n.clone()).collect();
        let query = pick.query.trim().to_string();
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
                    let (lane, key) = (name.trim().to_string(), pick.key.clone());
                    self.close_lane_pick();
                    self.move_to_lane(key, Some(lane), true);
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
                let key = pick.key.clone();
                match choices.get(pick.selected).cloned() {
                    Some(LaneChoice::Lane(lane)) => {
                        self.close_lane_pick();
                        self.move_to_lane(key, Some(lane), false);
                    }
                    Some(LaneChoice::NoLane) => {
                        self.close_lane_pick();
                        self.move_to_lane(key, None, false);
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

    /// Moves the PR `key` to the lane `lane`, or out of its lane (`None`). Without `create`, the lane must be in the
    /// config still (a lane picked from a list: renamed or deleted since, the move is refused, not made to a new lane
    /// of its old name); with it, a missing lane is made ("New lane…"). `L`'s choice, and a row dropped on a lane.
    pub(crate) fn move_to_lane(&mut self, key: String, lane: Option<String>, create: bool) {
        let prs = vec![key];
        self.organize(match lane {
            Some(lane) => Op::LaneSet { lane, prs, create },
            None => Op::LaneUnset { prs },
        });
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
        // A worker reads them, not the key: the list says "reading…" until then. After the edit being saved, if one is:
        // a read sent now could see the file before it, and its answer come after the edit's.
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        let read_deferred = !self.organizing.is_empty();
        if !read_deferred {
            self.effects.push(Effect::Lanes(LanesRead { id, path }));
        }
        self.lanes_edit = Some(LanesEdit { reading: Some(id), read_deferred, ..LanesEdit::default() });
        self.mode = Mode::Lanes;
    }

    /// `:lanes`' keys: move (j/k), K/J (or shift+↑/↓) move the lane up or down, r or enter renames, d deletes (a
    /// confirm), n makes one, esc closes. A name's input: type, enter saves, esc cancels; the delete's confirm: y or
    /// enter deletes, n or esc keeps it. While an edit is saved, the list read, or after a read back that failed: only
    /// the moves and esc, the keys that edit do nothing.
    pub(crate) fn lanes_key(&mut self, ev: KeyEvent) {
        let saving = !self.organizing.is_empty();
        let Some(edit) = self.lanes_edit.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        // The list says why ("saving…", "reading…", the read back's error).
        let blocked = saving || edit.reading.is_some() || edit.stale.is_some();
        let names = edit.names();
        edit.selected = edit.selected.min(names.len().saturating_sub(1));
        // A letter as it is typed: shift only (K, J), not ctrl+n (a move) nor alt.
        let plain = !ev.modifiers.intersects(KeyModifiers::CONTROL | KeyModifiers::ALT);
        let op = match edit.input.as_mut() {
            Some(LanesInput::Delete { lane }) => match ev.code {
                KeyCode::Char('y') | KeyCode::Enter if blocked => None,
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
                KeyCode::Enter if blocked => None,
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
            None if ev.code == KeyCode::Esc || (plain && ev.code == KeyCode::Char('q')) => {
                self.lanes_edit = None;
                self.mode = Mode::Normal;
                return;
            }
            None if blocked => {
                // Shift+↑/↓ reorder: not now. Shift+tab moves.
                let reorder =
                    ev.modifiers.contains(KeyModifiers::SHIFT) && matches!(ev.code, KeyCode::Up | KeyCode::Down);
                if let Some(delta) = cursor_move(&ev, true).filter(|_| !reorder) {
                    edit.move_cursor(delta);
                }
                None
            }
            None => {
                let shift = ev.modifiers.contains(KeyModifiers::SHIFT);
                let lane = names.get(edit.selected).cloned();
                let up = (plain && ev.code == KeyCode::Char('K')) || (shift && ev.code == KeyCode::Up);
                let down = (plain && ev.code == KeyCode::Char('J')) || (shift && ev.code == KeyCode::Down);
                match (ev.code, lane) {
                    (KeyCode::Char('n'), _) if plain => {
                        edit.input = Some(LanesInput::New { name: String::new() });
                        None
                    }
                    // Up: from position `selected + 1` to `selected`; down: to `selected + 2`. The cursor follows the
                    // lane once the file has it there (`lanes_read_back`).
                    (_, Some(lane)) if up && edit.selected > 0 => Some(Op::LaneMove { lane, position: edit.selected }),
                    (_, Some(lane)) if down && edit.selected + 1 < names.len() => {
                        Some(Op::LaneMove { lane, position: edit.selected + 2 })
                    }
                    _ if up || down => None,
                    (KeyCode::Char('r'), Some(lane)) | (KeyCode::Enter, Some(lane)) if plain => {
                        edit.input = Some(LanesInput::Rename { name: lane.clone(), lane });
                        None
                    }
                    (KeyCode::Char('d'), Some(lane)) if plain => {
                        edit.input = Some(LanesInput::Delete { lane });
                        None
                    }
                    _ => {
                        if let Some(delta) = cursor_move(&ev, true) {
                            edit.move_cursor(delta);
                        }
                        None
                    }
                }
            }
        };
        if let Some(op) = op {
            if let Some(edit) = self.lanes_edit.as_mut() {
                edit.input = None;
                edit.moved_since_asked = false;
            }
            self.organize(op);
        }
    }

    /// `:lanes`' read: the list, if it is still the one that asked (closed meanwhile, or opened again, it is not). A
    /// list that can't be read closes, with why.
    pub(crate) fn lanes_read(&mut self, id: u64, result: Result<Vec<LaneEntry>, String>) {
        let Some(edit) = self.lanes_edit.as_mut().filter(|e| e.reading == Some(id)) else { return };
        match result {
            Ok(lanes) => {
                edit.reading = None;
                edit.stale = None;
                let name = edit.selected_name();
                edit.reload(lanes, name.as_deref());
            }
            Err(e) => {
                self.lanes_edit = None;
                self.mode = Mode::Normal;
                self.warn(format!("Could not read the lanes: {e}"));
            }
        }
    }

    /// `:lanes`' list after the answer to `op` (`ok`: done), from the lanes the worker read back after it, under the same
    /// lock: the same lane selected, under its new name after a rename it made, or the lane it made when the cursor did
    /// not move since it was asked for. A list opened while the edit was saved sends its read now, and waits for it; a
    /// read on its way stands. A read back that failed leaves the list as it was, stale, and its error is returned to be
    /// said.
    pub(crate) fn lanes_read_back(
        &mut self,
        op: &Op,
        ok: bool,
        lanes: Result<Vec<LaneEntry>, String>,
    ) -> Option<String> {
        let edit = self.lanes_edit.as_mut()?;
        if edit.read_deferred {
            edit.read_deferred = false;
            let (id, path) = (edit.reading?, self.config_path.clone()?);
            self.effects.push(Effect::Lanes(LanesRead { id, path }));
            return None;
        }
        if edit.reading.is_some() {
            return None;
        }
        let lanes = match lanes {
            Ok(lanes) => lanes,
            Err(e) => {
                edit.stale = Some(e.clone());
                return Some(e);
            }
        };
        let cur = edit.selected_name();
        let name = match op {
            Op::LaneRename { lane, to } if ok && cur.as_deref().is_some_and(|n| unicase::eq(n, lane.as_str())) => {
                Some(to.clone())
            }
            Op::LaneNew { lane } if ok && !edit.moved_since_asked => Some(lane.clone()),
            _ => cur,
        };
        edit.stale = None;
        edit.reload(lanes, name.as_deref());
        None
    }
}
