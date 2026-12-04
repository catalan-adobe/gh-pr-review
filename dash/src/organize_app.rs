//! The app's side of holds: `H` puts the selected PR on hold, with an optional one-line note, or takes it off hold; on
//! a PR held through its lane, it says so and offers to take the lane off hold (a confirm). On a lane's header (the
//! lane view), the same for the lane; on a held lane's, in ON HOLD, off hold. Each edit is the one `gh pr-review hold`,
//! `unhold` and `lane hold`/`unhold` make (`organize::apply`), run in a worker as `x` runs its own; the status is read
//! again after a change. `L` and `:lanes` (`lanes_app.rs`) send their edits here too.

use crate::app::{App, Effect, Mode};
use crate::grouping::GroupId;
use crate::jobs_app::Dialog;
use crate::model::{Hold, PrRef};
use crate::organize::{self, LaneEntry, Op, Outcome};
use std::path::PathBuf;

/// What an edit says with `--fixtures`.
pub(crate) const FIXTURES: &str = "fixtures: holds and lanes aren't saved";

/// What a key that edits says while the last edit is saved.
pub(crate) const SAVING: &str = "Saving the config…: one edit at a time";

/// What `H` says with an older CLI, which lists no holds.
const NO_HOLDS: &str = "This gh pr-review lists no holds: update it (gh extension upgrade pr-review), then H holds";

/// What `H` puts on hold: a PR (its key) or a lane (its name).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HoldTarget {
    Pr(String),
    Lane(String),
}

/// `H`'s input: what to put on hold, and the note typed so far.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HoldInput {
    pub target: HoldTarget,
    pub note: String,
}

/// An edit of the config's holds and lanes, for the worker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrganizeRequest {
    pub id: u64,
    pub path: PathBuf,
    pub op: Op,
    /// The day of a new hold, `YYYY-MM-DD`.
    pub today: String,
}

/// Runs an edit, then reads the lanes back under the same lock (`:lanes`' list): for the worker.
pub fn organize_work(req: &OrganizeRequest) -> (Result<Outcome, String>, Result<Vec<LaneEntry>, String>) {
    organize::apply_then_lanes(&req.path, &req.op, &req.today)
}

/// `:lanes`' read of the config's lanes, for the worker: the list it opens with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanesRead {
    pub id: u64,
    pub path: PathBuf,
}

/// Reads the lanes: for the worker.
pub fn lanes_work(req: &LanesRead) -> Result<Vec<LaneEntry>, String> {
    organize::lanes(&req.path)
}

impl App {
    /// `H` on the selected PR: the note's input when it is not held, the edit that takes it off hold when it is, the
    /// confirm for its lane when it is held through it. On a lane's header: the lane's note; on a held lane's, the edit
    /// that takes it off hold.
    pub(crate) fn hold_key(&mut self) {
        let lane = self.selected_header().map(|h| h.id.clone());
        let pr = self.selected_pr().map(|pr| (pr.key.clone(), pr.hold.clone()));
        if pr.is_none() && !matches!(lane, Some(GroupId::Lane(_) | GroupId::HeldLane(_))) {
            self.info("H puts the selected PR on hold: z unfolds the group");
            return;
        }
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        if self.saving() {
            return;
        }
        let supported = self.holds_supported();
        let (key, hold) = match (pr, lane) {
            (Some(pr), _) => pr,
            (None, Some(GroupId::HeldLane(lane))) => return self.organize(Op::LaneUnhold { lane }),
            (None, Some(GroupId::Lane(_))) if !supported => return self.warn(NO_HOLDS),
            (None, Some(GroupId::Lane(lane))) => {
                self.hold_input = Some(HoldInput { target: HoldTarget::Lane(lane), note: String::new() });
                self.mode = Mode::Hold;
                return;
            }
            _ => return,
        };
        match hold {
            // An older CLI lists no holds: a hold written now would neither show nor be undone here.
            None if !supported => self.warn(NO_HOLDS),
            None => {
                self.hold_input = Some(HoldInput { target: HoldTarget::Pr(key), note: String::new() });
                self.mode = Mode::Hold;
            }
            Some(Hold { lane: Some(lane), note, .. }) => {
                self.set_dialog(Some(Dialog::LaneUnhold { key, lane, note, selected: 0 }))
            }
            Some(_) => self.organize(Op::Unhold { prs: vec![key] }),
        }
    }

    /// The note's keys: type, backspace, ctrl+u clears, enter puts the PR on hold (an empty note: none), esc cancels.
    pub(crate) fn hold_note_key(&mut self, ev: crossterm::event::KeyEvent) {
        use crossterm::event::{KeyCode, KeyModifiers};
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        let saving = !self.organizing.is_empty();
        let Some(input) = self.hold_input.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        match ev.code {
            KeyCode::Esc => {
                self.mode = Mode::Normal;
                self.hold_input = None;
            }
            // The note kept until the last edit is saved.
            KeyCode::Enter if saving => self.info(SAVING),
            KeyCode::Enter => {
                self.mode = Mode::Normal;
                if let Some(HoldInput { target, note }) = self.hold_input.take() {
                    let note = Some(note.trim().to_string()).filter(|n| !n.is_empty());
                    self.organize(match target {
                        HoldTarget::Pr(key) => Op::Hold { prs: vec![key], note },
                        HoldTarget::Lane(lane) => Op::LaneHold { lane, note },
                    });
                }
            }
            KeyCode::Char('u') if ctrl => input.note.clear(),
            KeyCode::Backspace => {
                input.note.pop();
            }
            KeyCode::Char(c) if !ctrl && !c.is_control() => input.note.push(c),
            _ => {}
        }
    }

    /// The confirm's choice: the lane off hold.
    pub(crate) fn unhold_lane(&mut self, lane: String) {
        self.organize(Op::LaneUnhold { lane });
    }

    /// Whether the CLI reads the config's holds and lanes (`Status::holds_supported`): an older one lists none, and an
    /// edit made now would neither show nor be undone here. `H`, `L` and `:lanes` write nothing then.
    pub(crate) fn holds_supported(&self) -> bool {
        self.status.as_ref().is_some_and(|s| s.holds_supported())
    }

    /// Whether an edit waits for its answer: one at a time, so that the edits are made in the order they were asked
    /// for (each runs in a worker of its own, and the config's lock does not order them). Says so when it does: the key
    /// that asked for another does nothing.
    pub(crate) fn saving(&mut self) -> bool {
        if self.organizing.is_empty() {
            return false;
        }
        self.info(SAVING);
        true
    }

    /// Asks the worker for the edit; the answer says how it went (`organize_answered`). A quit waits for it
    /// (`organizing`): the worker is not waited for at exit, and the edit would be lost. Not with fixtures: the live
    /// config would change, and the list, read from files, wouldn't show it.
    pub(crate) fn organize(&mut self, op: Op) {
        if self.fixtures {
            self.warn(FIXTURES);
            return;
        }
        if self.saving() {
            return;
        }
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.organizing.push(id);
        self.effects.push(Effect::Organize(OrganizeRequest { id, path, op, today: organize::today() }));
    }

    /// The worker's answer to the edit `id`: what changed, then a refresh; `lanes`, the lanes it read back after it, for
    /// `:lanes` (`lanes_read_back`: a failed read back is said with the edit's outcome). A hold or a lane edit reads
    /// nothing and lights nothing (`turn_reads`). A failure cancels a quit asked for meanwhile: the error is to be seen
    /// first.
    pub(crate) fn organize_answered(
        &mut self,
        id: u64,
        op: Op,
        result: Result<Outcome, String>,
        lanes: Result<Vec<LaneEntry>, String>,
    ) {
        self.organizing.retain(|i| *i != id);
        let unread = self.lanes_read_back(&op, result.is_ok(), lanes);
        let unread = unread.map(|e| format!(" · saved, but could not read the lanes back: {e}"));
        let out = match result {
            Ok(out) => out,
            Err(e) => {
                self.should_quit = false;
                let what = match &op {
                    Op::Hold { prs, .. } => format!("put {} on hold", short(prs)),
                    Op::Unhold { prs } => format!("take {} off hold", short(prs)),
                    Op::LaneHold { lane, .. } => format!("put the lane {lane} on hold"),
                    Op::LaneUnhold { lane } => format!("take the lane {lane} off hold"),
                    Op::LaneSet { lane, prs, .. } => format!("move {} to the lane {lane}", short(prs)),
                    Op::LaneUnset { prs } => format!("take {} out of its lane", short(prs)),
                    Op::LaneNew { lane } => format!("make the lane {lane}"),
                    Op::LaneRename { lane, to } => format!("rename the lane {lane} {to}"),
                    Op::LaneDelete { lane } => format!("delete the lane {lane}"),
                    Op::LaneMove { lane, .. } => format!("move the lane {lane}"),
                };
                self.warn(format!("Could not {what}: {e}"));
                return;
            }
        };
        let text = out.lines.join(" · ");
        if !out.changed {
            match unread {
                Some(unread) => self.warn(format!("{text}{unread}")),
                None => self.info(text),
            }
            return;
        }
        self.follow_lane(&op);
        let undo = match &op {
            Op::Hold { .. } | Op::LaneHold { .. } => " (H takes it off hold)",
            Op::Unhold { .. } => " (H puts it back)",
            _ => "",
        };
        match unread {
            Some(unread) => self.warn(format!("{text}{undo}{unread}")),
            None => self.info(format!("{text}{undo}")),
        }
        self.refresh_after_config();
    }

    /// A lane renamed, held or taken off hold keeps its fold, and the cursor on its header (`follow`: found in the rows
    /// the next status gives; in ON HOLD once held, which unfolds to show it).
    fn follow_lane(&mut self, op: &Op) {
        let moves = match op {
            Op::LaneRename { lane, to } => vec![
                (GroupId::Lane(lane.clone()), GroupId::Lane(to.clone())),
                (GroupId::HeldLane(lane.clone()), GroupId::HeldLane(to.clone())),
            ],
            Op::LaneHold { lane, .. } => vec![(GroupId::Lane(lane.clone()), GroupId::HeldLane(lane.clone()))],
            Op::LaneUnhold { lane } => vec![(GroupId::HeldLane(lane.clone()), GroupId::Lane(lane.clone()))],
            _ => return,
        };
        // The header the cursor goes to once the status comes, else the one it is on: a lane held, then renamed, before
        // the status read after the hold is in ON HOLD, whatever header the list still shows.
        let at = self.follow.clone().or_else(|| self.selected_group.clone());
        for (from, to) in moves {
            if self.folded.remove(&from) {
                self.folded.insert(to.clone());
            }
            if at.as_ref() == Some(&from) {
                if matches!(to, GroupId::HeldLane(_)) {
                    self.folded.remove(&GroupId::OnHold);
                }
                self.follow = Some(to);
            }
        }
    }
}

fn short(prs: &[String]) -> String {
    prs.iter().map(|k| PrRef::parse(k).short()).collect::<Vec<_>>().join(", ")
}
