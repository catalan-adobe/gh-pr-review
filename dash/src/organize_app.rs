//! The app's side of holds: `H` puts the selected PR on hold, with an optional one-line note, or takes it off hold; on
//! a PR held through its lane, it says so and offers to take the lane off hold (a confirm). Each edit is the one
//! `gh pr-review hold`, `unhold` and `lane unhold` make (`organize::apply`), run in a worker as `x` runs its own; the
//! status is read again after a change.

use crate::app::{App, Effect, Mode};
use crate::jobs_app::Dialog;
use crate::model::{Hold, PrRef};
use crate::organize::{self, Op, Outcome};
use std::path::PathBuf;

/// `H`'s input: the PR to put on hold, and the note typed so far.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HoldInput {
    pub key: String,
    pub note: String,
}

/// An edit of the config's holds, for the worker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrganizeRequest {
    pub id: u64,
    pub path: PathBuf,
    pub op: Op,
    /// The day of a new hold, `YYYY-MM-DD`.
    pub today: String,
}

/// Runs an edit: for the worker.
pub fn organize_work(req: &OrganizeRequest) -> Result<Outcome, String> {
    organize::apply(&req.path, &req.op, &req.today)
}

impl App {
    /// `H` on the selected PR: the note's input when it is not held, the edit that takes it off hold when it is, the
    /// confirm for its lane when it is held through it.
    pub(crate) fn hold_key(&mut self) {
        let Some(pr) = self.selected_pr() else {
            self.info("H puts the selected PR on hold: z unfolds the group");
            return;
        };
        let (key, hold) = (pr.key.clone(), pr.hold.clone());
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        let supported = self.status.as_ref().is_some_and(|s| s.holds_supported());
        match hold {
            // An older CLI lists no holds: a hold written now would neither show nor be undone here.
            None if !supported => {
                self.warn("This gh pr-review lists no holds: update it (gh extension upgrade pr-review), then H holds")
            }
            None => {
                self.hold_input = Some(HoldInput { key, note: String::new() });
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
        let Some(input) = self.hold_input.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        match ev.code {
            KeyCode::Esc => {
                self.mode = Mode::Normal;
                self.hold_input = None;
            }
            KeyCode::Enter => {
                self.mode = Mode::Normal;
                if let Some(HoldInput { key, note }) = self.hold_input.take() {
                    let note = Some(note.trim().to_string()).filter(|n| !n.is_empty());
                    self.organize(Op::Hold { prs: vec![key], note });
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

    /// Asks the worker for the edit; the answer says how it went (`organize_answered`). A quit waits for it
    /// (`organizing`): the worker is not waited for at exit, and the edit would be lost. Not with fixtures: the live
    /// config would change, and the list, read from files, wouldn't show it.
    fn organize(&mut self, op: Op) {
        if self.fixtures {
            self.warn("fixtures: holds and lanes aren't saved");
            return;
        }
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.organizing.push(id);
        self.effects.push(Effect::Organize(OrganizeRequest { id, path, op, today: organize::today() }));
    }

    /// The worker's answer to the edit `id`: what changed, then a refresh. A hold reads nothing and lights nothing
    /// (`turn_reads`). A failure cancels a quit asked for meanwhile: the error is to be seen first.
    pub(crate) fn organize_answered(&mut self, id: u64, op: Op, result: Result<Outcome, String>) {
        self.organizing.retain(|i| *i != id);
        let out = match result {
            Ok(out) => out,
            Err(e) => {
                self.should_quit = false;
                let what = match &op {
                    Op::Hold { prs, .. } => format!("put {} on hold", short(prs)),
                    Op::Unhold { prs } => format!("take {} off hold", short(prs)),
                    Op::LaneUnhold { lane } => format!("take the lane {lane} off hold"),
                    _ => "edit the config".into(),
                };
                self.warn(format!("Could not {what}: {e}"));
                return;
            }
        };
        let text = out.lines.join(" · ");
        if !out.changed {
            self.info(text);
            return;
        }
        let undo = match &op {
            Op::Hold { .. } => " (H takes it off hold)",
            Op::Unhold { .. } => " (H puts it back)",
            _ => "",
        };
        self.info(format!("{text}{undo}"));
        self.refresh_after_config();
    }
}

fn short(prs: &[String]) -> String {
    prs.iter().map(|k| PrRef::parse(k).short()).collect::<Vec<_>>().join(", ")
}
