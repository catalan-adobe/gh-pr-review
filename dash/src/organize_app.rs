//! The app's side of holds: `H` puts the selected PR on hold, with an optional one-line note, or takes it off hold; on
//! a PR held through its lane, it says so and offers to take the lane off hold (a confirm). Each edit is the one
//! `gh pr-review hold`, `unhold` and `lane unhold` make (`organize::apply`), run in a worker as `x` runs its own; the
//! status is read again after a change.

use crate::app::{App, Effect, Mode};
use crate::jobs_app::Dialog;
use crate::model::{Hold, Pr, PrRef};
use crate::organize::{self, Op, Outcome};
use crate::turn_reads;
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
    /// (`organizing`): the worker is not waited for at exit, and the edit would be lost.
    fn organize(&mut self, op: Op) {
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.organizing.push(id);
        self.effects.push(Effect::Organize(OrganizeRequest { id, path, op, today: organize::today() }));
    }

    /// The worker's answer to the edit `id`: what changed, then a refresh. The PRs whose hold changed keep their unread
    /// state (`keep_reads`). A failure cancels a quit asked for meanwhile: the error is to be seen first.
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
        self.keep_reads(&op);
        let undo = match &op {
            Op::Hold { .. } => " (H takes it off hold)",
            Op::Unhold { .. } => " (H puts it back)",
            _ => "",
        };
        self.info(format!("{text}{undo}"));
        self.refresh_after_config();
    }

    /// Your own `H` lights no dot and hides none (`turn_reads` keeps a PR's held and turn acknowledgments apart, so a
    /// hold changes neither): a read PR put on hold has the event it shows held read; a held PR taken off hold while its
    /// held event is unread stays unread, its turn's acknowledgment dropped (a new request on the same commit leaves
    /// the turn's event as it was read before).
    fn keep_reads(&mut self, op: &Op) {
        let Some(status) = &self.status else { return };
        let mut held_read = Vec::new();
        let mut unread_off = Vec::new();
        for pr in &status.prs {
            let unread = self.turn_reads.unread(pr);
            match op {
                Op::Hold { prs, note } if listed(prs, pr) && !pr.is_held() && !unread => {
                    let hold = Hold { note: note.clone(), since: Some(organize::today()), lane: None };
                    held_read.push(Pr { hold: Some(hold), ..pr.clone() });
                }
                Op::Unhold { prs } if listed(prs, pr) && unread => unread_off.push(pr.clone()),
                Op::LaneUnhold { lane } if unread && pr.hold.as_ref().and_then(|h| h.lane.as_ref()) == Some(lane) => {
                    unread_off.push(pr.clone())
                }
                _ => {}
            }
        }
        for pr in &held_read {
            if let Some(event) = turn_reads::event(pr) {
                self.turn_reads.mark(pr, &event);
            }
        }
        for pr in &unread_off {
            self.turn_reads.forget_turn(pr);
        }
    }
}

fn listed(prs: &[String], pr: &Pr) -> bool {
    prs.iter().any(|k| k.eq_ignore_ascii_case(&pr.key))
}

fn short(prs: &[String]) -> String {
    prs.iter().map(|k| PrRef::parse(k).short()).collect::<Vec<_>>().join(", ")
}
