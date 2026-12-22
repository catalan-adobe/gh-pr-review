//! The app's side of the shepherd: its drafts (`shepherd inbox --json`, read in a worker on start, with every status
//! refresh and after each shepherd action), the Inbox view (`I`) and the Shepherd tab, `s` (the shepherd on a PR, as a
//! job), `A` (approve, after a confirm that shows the exact text), `E` (edit, in `$EDITOR`) and `X` (reject, with a
//! reason).
//!
//! Approve and reject are short CLI commands run in a worker, not jobs: their answer goes on the message line, then the
//! inbox and the status are read again. Edit hands the terminal over to `gh pr-review shepherd edit <id>`.

use crate::app::{App, Effect, View};
use crate::keys::Action;
use crate::model::{Inbox, Proposal};

/// What `shepherd approve` or `reject` does to a draft.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShepherdOp {
    /// `shepherd approve <id> --revision <revision> -y`: it posts the draft whose revision the dialog showed.
    Approve { id: String, revision: String },
    /// `shepherd reject <id> [--reason <text>]`.
    Reject { id: String, reason: String },
}

impl ShepherdOp {
    pub fn id(&self) -> &str {
        match self {
            ShepherdOp::Approve { id, .. } | ShepherdOp::Reject { id, .. } => id,
        }
    }
}

/// A shepherd command for the worker; `id` tells its answer from another's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShepherdRequest {
    pub id: u64,
    pub op: ShepherdOp,
}

/// The drafts, how their reads go, and the Inbox view's place.
#[derive(Debug, Clone, Default)]
pub struct InboxState {
    /// The last inbox read that succeeded, kept while it is read again and when that fails.
    pub data: Option<Inbox>,
    /// The last read's error; none after a success.
    pub error: Option<String>,
    /// Reads asked for and answered, one at a time: a read asked for while one runs follows it (`again`).
    pub(crate) seq: u64,
    pub(crate) done: u64,
    pub(crate) reading: Option<u64>,
    /// Unix seconds: when the read running (or the last one) started.
    pub(crate) started_at: i64,
    pub(crate) again: bool,
    /// Shepherd jobs whose toast waits for an inbox read started after their end: (job ID, read).
    pub(crate) awaiting: Vec<(String, u64)>,
    /// The drafts each shepherd job of this dashboard found pending when it started, by job ID: not the job's own.
    pub(crate) before: std::collections::HashMap<String, Vec<String>>,
    /// The shepherd command running (approve, reject): its request and the draft's id.
    pub busy: Option<(u64, ShepherdOp)>,
    /// The Inbox view: the selected draft (by id: it stays selected when the inbox is read again), its row, and
    /// whether the keys scroll its text (`tab`, `enter`): one focus, which the renderer reads too (`on_text`): beside
    /// the list on a wide screen, full screen on a narrow one, whatever the size was when it was given.
    pub selected: Option<String>,
    pub cursor: usize,
    pub text_focus: bool,
    /// The text's scroll, its rows and the rows on screen: written by the renderer, as the detail's.
    pub scroll: u16,
    pub content_height: u16,
    pub view_height: u16,
    /// The list's first row on screen and its height, written by the renderer.
    pub list_offset: usize,
    pub list_height: usize,
    /// `X`: the draft to reject, and the reason typed so far.
    pub reject: Option<(Proposal, String)>,
}

impl InboxState {
    /// The pending drafts, newest first; none before the first read.
    pub fn pending(&self) -> Vec<&Proposal> {
        self.data.as_ref().map(Inbox::pending).unwrap_or_default()
    }

    /// The PR's pending drafts, newest first.
    pub fn for_pr(&self, key: &str) -> Vec<&Proposal> {
        self.data.as_ref().map(|i| i.for_pr(key)).unwrap_or_default()
    }

    pub fn count(&self) -> usize {
        self.pending().len()
    }

    /// The selected draft of the Inbox view: the one selected while it is pending, else the one on its row.
    pub fn selected_draft(&self) -> Option<&Proposal> {
        let pending = self.pending();
        let by_id = self.selected.as_deref().and_then(|id| pending.iter().find(|p| p.id == id).copied());
        by_id.or_else(|| pending.get(crate::app::cursor_within(self.cursor, pending.len())).copied())
    }

    /// Whether the keys scroll the selected draft's text, which then shows: full screen on a narrow screen.
    pub fn on_text(&self) -> bool {
        self.text_focus && self.selected_draft().is_some()
    }

    /// The selected draft's row.
    pub fn selected_row(&self) -> Option<usize> {
        let id = self.selected_draft()?.id.clone();
        self.pending().iter().position(|p| p.id == id)
    }

    /// Selects the draft on `row` (clamped); its text starts at the top.
    fn select(&mut self, row: usize) {
        let pending = self.pending();
        let row = crate::app::cursor_within(row, pending.len());
        let id = pending.get(row).map(|p| p.id.clone());
        if id != self.selected {
            self.scroll = 0;
        }
        self.selected = id;
        self.cursor = row;
    }

    /// After a read: the selected draft stays selected while it is pending; else the one now on its row.
    fn keep_selection(&mut self) {
        let row = self.selected_row().unwrap_or(self.cursor);
        self.select(row);
    }
}

impl App {
    /// Reads the inbox: now, or after the read running.
    pub(crate) fn read_inbox(&mut self) {
        if self.inbox.reading.is_some() {
            self.inbox.again = true;
            return;
        }
        self.inbox.seq += 1;
        self.inbox.reading = Some(self.inbox.seq);
        self.inbox.started_at = crate::jobs_app::unix_now();
        self.effects.push(Effect::Inbox(self.inbox.seq));
    }

    /// The inbox read to wait for, for something that ended at `ended_at`: the one running when it started after, else
    /// the next (now, or after the one running). `None` when the last read, answered and not failed, started after it:
    /// its inbox is the one to show, now. Never a read already answered: nothing would answer it again.
    pub(crate) fn inbox_after(&mut self, ended_at: i64) -> Option<u64> {
        let covers = ended_at < self.inbox.started_at;
        if let Some(current) = self.inbox.reading {
            if covers {
                return Some(current);
            }
            self.inbox.again = true;
            return Some(self.inbox.seq + 1);
        }
        if covers && self.inbox.done == self.inbox.seq && self.inbox.data.is_some() && self.inbox.error.is_none() {
            return None;
        }
        self.read_inbox();
        Some(self.inbox.seq)
    }

    /// Takes the inbox (fixtures, tests): as a read's answer.
    pub fn set_inbox(&mut self, result: Result<Inbox, String>) {
        self.inbox.seq += 1;
        self.inbox.reading = Some(self.inbox.seq);
        self.inbox_answered(self.inbox.seq, result);
    }

    /// A read answered: a failure keeps the drafts read before. The shepherd jobs' toasts that waited for it show; a
    /// read asked for meanwhile starts.
    pub(crate) fn inbox_answered(&mut self, id: u64, result: Result<Inbox, String>) {
        if self.inbox.reading != Some(id) {
            return;
        }
        self.inbox.reading = None;
        self.inbox.done = id;
        let ok = result.is_ok();
        match result {
            Ok(inbox) => {
                self.inbox.data = Some(inbox);
                self.inbox.error = None;
                self.inbox.keep_selection();
                self.check_approve_dialog();
            }
            Err(e) => self.inbox.error = Some(e),
        }
        let (ready, waiting): (Vec<_>, Vec<_>) = self.inbox.awaiting.drain(..).partition(|(_, n)| *n <= id);
        self.inbox.awaiting = waiting;
        for (job, _) in ready {
            self.show_shepherd_toast(&job, ok);
        }
        if self.inbox.again {
            self.inbox.again = false;
            self.read_inbox();
        }
    }
}

impl App {
    /// The inbox read again while `A`'s dialog is open: a draft whose text (its revision, its preview) is no longer
    /// the one the dialog shows closes it, said, so that what is approved is always what was on screen; so does a
    /// draft no longer pending. The same draft leaves it as it is.
    fn check_approve_dialog(&mut self) {
        let Some(crate::jobs_app::Dialog::Approve { draft: shown, .. }) = &self.dialog else { return };
        let now = self.inbox.data.as_ref().and_then(|i| i.find(&shown.id)).filter(|p| p.is_pending());
        let text = match now {
            Some(p) if p.revision == shown.revision && p.preview == shown.preview => return,
            Some(_) => {
                let key = self
                    .keymap
                    .hint(Action::ApproveDraft, self.theme.ascii)
                    .unwrap_or_else(|| format!(":{}", Action::ApproveDraft.name()));
                format!("{} changed while its dialog was open: nothing approved; {key} shows the new text", shown.id)
            }
            None => format!("{} is no longer pending: nothing approved", shown.id),
        };
        self.set_dialog(None);
        self.warn(text);
    }
}

impl App {
    /// The draft `A`, `E` and `X` act on: the inbox's selected one; on the dashboard, the newest draft of the selected
    /// PR while its Shepherd tab is on screen. `None` elsewhere (said: they act on a draft that is on screen).
    pub fn draft_in_view(&self) -> Option<Proposal> {
        match self.view {
            View::Inbox => self.inbox.selected_draft().cloned(),
            View::Dashboard if self.tab == crate::app::Tab::Shepherd && self.detail_visible() => {
                let key = self.selected.as_deref()?;
                self.inbox.for_pr(key).first().map(|p| (*p).clone())
            }
            _ => None,
        }
    }

    /// The draft `action` acts on, or why there is none; and the CLI, which runs it (not with `--fixtures`).
    fn draft_for(&mut self, action: Action) -> Option<Proposal> {
        let Some(draft) = self.draft_in_view() else {
            let key = |a: Action| self.keymap.hint(a, self.theme.ascii).unwrap_or_else(|| format!(":{}", a.name()));
            let text = format!(
                "{} acts on a shepherd draft on screen: {} opens the inbox, {} shows the PR's drafts",
                key(action),
                key(Action::Inbox),
                key(Action::TabShepherd)
            );
            self.info(text);
            return None;
        };
        if self.cli.is_none() {
            self.warn("The shepherd's drafts need the CLI, not --fixtures");
            return None;
        }
        Some(draft)
    }

    /// `A`: the confirm with the draft's target, account, action and exact texts (the CLI's preview). Approve is the
    /// default button for the risks the CLI rates none, low or medium; Cancel for a high one, or one it does not give.
    /// The draft is approved once all of it has been on screen.
    pub(crate) fn approve_draft(&mut self) {
        let Some(draft) = self.draft_for(Action::ApproveDraft) else { return };
        let selected = usize::from(!draft.risk().approve_by_default());
        self.set_dialog(Some(crate::jobs_app::Dialog::Approve { draft: Box::new(draft), selected }));
    }

    /// `E`: `gh pr-review shepherd edit <id>` takes the terminal: it opens `$VISUAL` or `$EDITOR` on a copy of the
    /// draft's text and keeps the edit, its marker and footer put back; then the inbox (the text) is read again.
    pub(crate) fn edit_draft(&mut self) {
        let Some(draft) = self.draft_for(Action::EditDraft) else { return };
        if draft.action == "none" {
            self.info(format!("{} posts nothing: there is no text to edit", draft.id));
            return;
        }
        let mut argv = self.cli.clone().unwrap_or_default();
        argv.extend(["shepherd".into(), "edit".into(), draft.id.clone()]);
        self.handover = Some(crate::actions_app::Handover {
            program: crate::handover::Program { argv, ..Default::default() },
            what: format!("the editor (shepherd edit {})", draft.id),
            note: Some("the draft's text is read again".into()),
            reads_inbox: true,
            ..Default::default()
        });
    }

    /// `X`: a one-line input for the reason, then `shepherd reject <id> --reason <text>` in a worker.
    pub(crate) fn ask_reject(&mut self) {
        let Some(draft) = self.draft_for(Action::RejectDraft) else { return };
        self.inbox.reject = Some((draft, String::new()));
        self.mode = crate::app::Mode::Reject;
    }

    /// The reason's keys: type, backspace, ctrl+u clears, enter rejects (an empty reason too: the CLI keeps none),
    /// esc cancels.
    pub(crate) fn reject_key(&mut self, ev: crossterm::event::KeyEvent) {
        use crossterm::event::{KeyCode, KeyModifiers};
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        let Some((_, input)) = self.inbox.reject.as_mut() else {
            self.mode = crate::app::Mode::Normal;
            return;
        };
        match ev.code {
            KeyCode::Esc => {
                self.mode = crate::app::Mode::Normal;
                self.inbox.reject = None;
            }
            KeyCode::Enter => {
                self.mode = crate::app::Mode::Normal;
                if let Some((draft, reason)) = self.inbox.reject.take() {
                    let reason = reason.trim().to_string();
                    self.request_shepherd(ShepherdOp::Reject { id: draft.id, reason });
                }
            }
            KeyCode::Char('u') if ctrl => input.clear(),
            KeyCode::Backspace => {
                input.pop();
            }
            KeyCode::Char(c) if !ctrl && !c.is_control() => input.push(c),
            _ => {}
        }
    }

    /// `I`: the inbox, the dashboard's selection kept.
    pub(crate) fn open_inbox(&mut self) {
        if self.view == View::Log {
            self.send_job(crate::jobs_worker::JobCmd::WatchLog(None));
            self.log = None;
        }
        self.pending.clear();
        self.view = View::Inbox;
        self.inbox.keep_selection();
    }

    /// The Inbox view's keys. False for the actions that work everywhere (help, palette, refresh, quit, the rounds'
    /// model); a PR's actions do nothing here.
    pub(crate) fn dispatch_inbox_view(&mut self, action: Action) -> bool {
        use Action::*;
        if matches!(action, Help | Palette | Refresh | Quit | SetModel) {
            return false;
        }
        let on_text = self.inbox.on_text();
        let page = |h: usize| (h / 2).max(1) as isize;
        let delta = match action {
            MoveDown => 1,
            MoveUp => -1,
            HalfPageDown | HalfPageUp => {
                let h = if on_text { self.inbox.view_height as usize } else { self.inbox.list_height };
                if action == HalfPageDown { page(h) } else { -page(h) }
            }
            First => isize::MIN / 2,
            Last => isize::MAX / 2,
            _ => 0,
        };
        match action {
            MoveDown | MoveUp | HalfPageDown | HalfPageUp | First | Last if on_text => {
                let max = self.inbox.content_height.saturating_sub(self.inbox.view_height) as isize;
                self.inbox.scroll = (self.inbox.scroll as isize).saturating_add(delta).clamp(0, max.max(0)) as u16;
            }
            MoveDown | MoveUp | HalfPageDown | HalfPageUp | First | Last => {
                let row = self.inbox.selected_row().unwrap_or(0) as isize;
                self.inbox.select(row.saturating_add(delta).max(0) as usize);
            }
            FocusNext | FocusPrev => self.inbox.text_focus = !on_text && self.inbox.selected_draft().is_some(),
            Open if self.inbox.selected_draft().is_some() => self.inbox.text_focus = true,
            Back if on_text => self.inbox.text_focus = false,
            Back | Inbox => {
                self.view = View::Dashboard;
                self.inbox.text_focus = false;
            }
            Jobs => self.open_jobs_view(),
            ApproveDraft => self.approve_draft(),
            EditDraft => self.edit_draft(),
            RejectDraft => self.ask_reject(),
            _ => {}
        }
        true
    }

    /// Runs `shepherd approve` or `reject` in a worker; one at a time.
    pub(crate) fn request_shepherd(&mut self, op: ShepherdOp) {
        if let Some((_, running)) = &self.inbox.busy {
            let what = if matches!(running, ShepherdOp::Approve { .. }) { "Approving" } else { "Rejecting" };
            self.warn(format!("{what} {}{}: one shepherd command at a time", running.id(), self.theme.ellipsis()));
            return;
        }
        let id = self.next_check_id;
        self.next_check_id += 1;
        let what = if matches!(op, ShepherdOp::Approve { .. }) { "Approving" } else { "Rejecting" };
        self.info(format!("{what} {}{}", op.id(), self.theme.ellipsis()));
        self.inbox.busy = Some((id, op.clone()));
        self.effects.push(Effect::Shepherd(ShepherdRequest { id, op }));
    }

    /// Approve or reject answered: its line on the message line (the URLs it posted; why not, a stale draft's
    /// reason), then the inbox and the status are read again, whichever way it went (a stale draft left the inbox). A
    /// draft that changed since its dialog showed it was not posted: said, and `A` shows the new text.
    pub(crate) fn shepherd_answered(
        &mut self,
        id: u64,
        op: ShepherdOp,
        result: Result<String, crate::cli::ShepherdFailure>,
    ) {
        if self.inbox.busy.as_ref().is_some_and(|(b, _)| *b == id) {
            self.inbox.busy = None;
        }
        let (done, failed) = match op {
            ShepherdOp::Approve { .. } => ("Approved", "Not approved"),
            ShepherdOp::Reject { .. } => ("Rejected", "Not rejected"),
        };
        match result {
            Ok(line) if line.is_empty() => self.info(format!("{done} {}", op.id())),
            Ok(line) => self.info(line),
            Err(e) if e.changed => self.warn(format!(
                "Not approved {}: the draft changed since it was shown, nothing posted; {} shows the new text",
                op.id(),
                self.keymap
                    .hint(Action::ApproveDraft, self.theme.ascii)
                    .unwrap_or_else(|| format!(":{}", Action::ApproveDraft.name()))
            )),
            Err(e) => self.warn(format!("{failed} {}: {}", op.id(), e.text)),
        }
        // The quit waited for it: its answer goes to the terminal after.
        if self.should_quit {
            self.exit_note = self.message.as_ref().map(|m| m.text.clone());
        }
        self.read_inbox();
        if self.refreshing {
            self.refresh_again = true;
        } else {
            self.start_refresh();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::{View, WorkerMsg};
    use crate::config::Config;
    use crate::keys::Keymap;
    use crate::model::parse_inbox;
    use crate::theme::{Mode, Theme};

    fn app() -> App {
        App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default())
    }

    fn inbox(ids: &[&str]) -> Inbox {
        let items: Vec<String> = ids
            .iter()
            .map(|id| format!(r#"{{"id":"{id}","key":"github.com/o/r#1","action":"comment.nudge","state":"pending"}}"#))
            .collect();
        parse_inbox(&format!(r#"{{"schema":1,"proposals":[{}]}}"#, items.join(","))).unwrap()
    }

    fn inbox_reads(app: &App) -> Vec<u64> {
        app.effects
            .iter()
            .filter_map(|e| match e {
                Effect::Inbox(id) => Some(*id),
                _ => None,
            })
            .collect()
    }

    fn key(c: char) -> crossterm::event::KeyEvent {
        crossterm::event::KeyEvent::new(crossterm::event::KeyCode::Char(c), crossterm::event::KeyModifiers::NONE)
    }

    fn code(c: crossterm::event::KeyCode) -> crossterm::event::KeyEvent {
        crossterm::event::KeyEvent::new(c, crossterm::event::KeyModifiers::NONE)
    }

    /// `I` opens the inbox; j/k move over the drafts, tab (or enter) moves the keys to the text, which they scroll;
    /// esc steps back, to the dashboard at last. The selected draft stays selected when the inbox is read again, and
    /// when it leaves the inbox, the one on its row is.
    #[test]
    fn the_inbox_view_keys() {
        use crossterm::event::KeyCode;
        let mut app = app();
        app.set_inbox(Ok(inbox(&["c", "b", "a"])));
        app.handle_key(key('I'));
        assert_eq!(app.view, View::Inbox);
        assert_eq!(app.inbox.selected_draft().map(|p| p.id.as_str()), Some("c"));
        app.handle_key(key('j'));
        app.handle_key(key('j'));
        app.handle_key(key('j'));
        assert_eq!(app.inbox.selected_draft().map(|p| p.id.as_str()), Some("a"), "the last one, no further");
        app.handle_key(key('k'));
        app.handle_key(code(KeyCode::Tab));
        assert!(app.inbox.text_focus);
        app.inbox.content_height = 30;
        app.inbox.view_height = 10;
        app.handle_key(key('j'));
        app.handle_key(key('G'));
        assert_eq!((app.inbox.scroll, app.inbox.selected_draft().unwrap().id.as_str()), (20, "b"));
        app.handle_key(code(KeyCode::Esc));
        assert!(!app.inbox.text_focus && app.view == View::Inbox);
        // Read again: "b" stays selected; once it is gone, the draft on its row.
        app.set_inbox(Ok(inbox(&["d", "c", "b", "a"])));
        assert_eq!(app.inbox.selected_draft().unwrap().id, "b");
        app.set_inbox(Ok(inbox(&["d", "c", "a"])));
        assert_eq!(app.inbox.selected_draft().unwrap().id, "a");
        // J and back; I and esc go back to the dashboard.
        app.handle_key(key('J'));
        assert_eq!(app.view, View::Jobs);
        app.handle_key(key('I'));
        assert_eq!(app.view, View::Inbox);
        app.handle_key(key('I'));
        assert_eq!(app.view, View::Dashboard);
        app.handle_key(key('I'));
        app.handle_key(code(KeyCode::Esc));
        assert_eq!(app.view, View::Dashboard);
        // A PR's keys do nothing in the inbox.
        app.handle_key(key('I'));
        app.handle_key(key('r'));
        assert!(app.dialog.is_none() && app.view == View::Inbox);
    }

    /// Narrow: enter shows the text full screen, esc goes back to the list.
    #[test]
    fn the_inbox_narrow() {
        use crossterm::event::KeyCode;
        let mut app = app();
        app.size = (80, 24);
        app.set_inbox(Ok(inbox(&["a"])));
        app.handle_key(key('I'));
        app.handle_key(code(KeyCode::Enter));
        assert!(app.inbox.on_text());
        app.handle_key(code(KeyCode::Esc));
        assert!(!app.inbox.on_text() && app.view == View::Inbox);
        // Nothing to read in an empty inbox.
        app.set_inbox(Ok(inbox(&[])));
        app.handle_key(code(KeyCode::Enter));
        assert!(!app.inbox.on_text());
    }

    /// A pending draft for PR 1: `risk` and `rest` (the preview and the revision) as the CLI's JSON gives them.
    pub(crate) fn draft_with(id: &str, action: &str, risk: &str, rest: &str) -> Inbox {
        parse_inbox(&format!(
            r#"{{"schema":1,"proposals":[{{"id":"{id}","key":"github.com/o/r#1","action":"{action}","state":"pending",
            "account":{{"host":"github.com","user":"me"}},"reason":"why","md_path":"/x.md","risk":{risk},{rest}}}]}}"#
        ))
        .unwrap()
    }

    /// A low-risk draft whose preview is one comment, `body`, at the revision `rev-<body>`.
    fn draft(id: &str, action: &str, body: &str) -> Inbox {
        let body = serde_json::to_string(body).unwrap();
        let rest = format!(
            r#""revision":"rev-{}","preview":[{{"kind":"comment","target":"github.com/o/r#1","body":{body}}}]"#,
            body.trim_matches('"')
        );
        draft_with(id, action, r#""low""#, &rest)
    }

    /// `A`: a confirm, Approve selected for the risks the CLI rates none, low or medium, and Cancel for a high one or
    /// one it does not give; Approve only once the whole text has been on screen; a draft whose preview the CLI could
    /// not render can't be approved. It runs `shepherd approve <id> --revision <revision> -y` in a worker.
    #[test]
    fn approve_asks_first() {
        use crate::jobs_app::{Choice, Dialog};
        use crossterm::event::KeyCode;
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "issue.follow-ups", "Body")));
        // Not on screen: said.
        app.handle_key(key('A'));
        assert!(app.dialog.is_none());
        assert!(app.message.as_ref().unwrap().text.starts_with("A acts on a shepherd draft on screen: I opens"));
        app.handle_key(key('I'));
        app.handle_key(key('A'));
        let Some(dialog @ Dialog::Approve { .. }) = &app.dialog else { panic!("{:?}", app.dialog) };
        assert_eq!(dialog.buttons()[dialog.selected()].1, Choice::Approve, "low risk: Approve");
        // Not drawn yet: not all of it seen.
        app.handle_key(code(KeyCode::Enter));
        assert!(app.dialog.is_some() && app.message.as_ref().unwrap().text.starts_with("Read the whole dialog"));
        app.dialog_view.seen_all = true;
        app.handle_key(code(KeyCode::Enter));
        assert!(app.dialog.is_none());
        let Some(Effect::Shepherd(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
        assert_eq!(req.op, ShepherdOp::Approve { id: "d1".into(), revision: "rev-Body".into() });
        // One at a time.
        app.handle_key(key('A'));
        app.dialog_view.seen_all = true;
        app.handle_key(key('y'));
        assert!(app.message.as_ref().unwrap().text.contains("one shepherd command at a time"));
        // The answer: its line, then the inbox and the status read again.
        app.effects.clear();
        app.on_worker(WorkerMsg::Shepherd {
            id: req.id,
            op: req.op.clone(),
            result: Ok("Applied d1: https://x".into()),
        });
        assert_eq!(app.message.as_ref().unwrap().text, "Applied d1: https://x");
        assert!(app.effects.iter().any(|e| matches!(e, Effect::Inbox(_))) && app.effects.contains(&Effect::Refresh));
        assert!(app.inbox.busy.is_none());
        // A stale draft: why, in red.
        app.on_worker(WorkerMsg::Shepherd {
            id: 99,
            op: ShepherdOp::Approve { id: "d1".into(), revision: "r".into() },
            result: Err("Not posted: the PR changed since the proposal (head). The proposal is stale: run …".into()),
        });
        let m = app.message.as_ref().unwrap();
        assert!(m.error && m.text.starts_with("Not approved d1: Not posted: the PR changed"), "{}", m.text);

        // The CLI's risk: Approve by default for none, low and medium; Cancel for high, or none given, or one this
        // dashboard does not know.
        let preview = r#""revision":"r","preview":[]"#;
        for (risk, default) in [
            (r#""none""#, Choice::Approve),
            (r#""medium""#, Choice::Approve),
            (r#""high""#, Choice::Cancel),
            ("null", Choice::Cancel),
            (r#""extreme""#, Choice::Cancel),
        ] {
            app.set_dialog(None);
            app.set_inbox(Ok(draft_with("d2", "comment.nudge", risk, preview)));
            app.handle_key(key('A'));
            let Some(dialog) = &app.dialog else { panic!() };
            assert_eq!(dialog.buttons()[dialog.selected()].1, default, "{risk}");
        }
        // No preview (the CLI could not render it), or no revision: Close only.
        app.set_dialog(None);
        app.set_inbox(Ok(draft_with("d3", "comment.nudge", r#""low""#, r#""revision":null,"preview":null"#)));
        app.handle_key(key('A'));
        assert_eq!(app.dialog.as_ref().unwrap().buttons(), vec![("Close", Choice::Cancel)]);
        app.set_dialog(None);
        app.set_inbox(Ok(draft_with("d3", "comment.nudge", r#""low""#, r#""revision":null,"preview":[]"#)));
        app.handle_key(key('A'));
        assert_eq!(app.dialog.as_ref().unwrap().buttons(), vec![("Close", Choice::Cancel)]);
        // No CLI (fixtures): said.
        app.set_dialog(None);
        app.cli = None;
        app.handle_key(key('A'));
        assert!(app.dialog.is_none() && app.message.as_ref().unwrap().text.contains("--fixtures"));
    }

    /// Approve's exit 7 (the draft changed since the dialog showed it): nothing posted, said, and the inbox read again;
    /// `A` opens the dialog again, on the new text.
    #[test]
    fn a_changed_draft_is_shown_again() {
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "comment.nudge", "Old")));
        app.handle_key(key('I'));
        app.handle_key(key('A'));
        app.dialog_view.seen_all = true;
        app.handle_key(key('y'));
        let Some(Effect::Shepherd(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
        assert_eq!(req.op, ShepherdOp::Approve { id: "d1".into(), revision: "rev-Old".into() });
        app.effects.clear();
        let changed = crate::cli::ShepherdFailure {
            text: "Not posted: the draft changed since it was shown".into(),
            changed: true,
        };
        app.on_worker(WorkerMsg::Shepherd { id: req.id, op: req.op, result: Err(changed) });
        let m = app.message.as_ref().unwrap();
        assert!(m.error, "{}", m.text);
        assert_eq!(
            m.text,
            "Not approved d1: the draft changed since it was shown, nothing posted; A shows the new text"
        );
        let Some(read) = inbox_reads(&app).first().copied() else { panic!("{:?}", app.effects) };
        assert!(app.dialog.is_none() && app.inbox.busy.is_none());
        app.on_worker(WorkerMsg::Inbox { id: read, result: Ok(draft("d1", "comment.nudge", "New")) });
        app.handle_key(key('A'));
        let Some(crate::jobs_app::Dialog::Approve { draft, .. }) = &app.dialog else { panic!("{:?}", app.dialog) };
        assert_eq!(draft.revision.as_deref(), Some("rev-New"));
    }

    /// `E`, then `A` before the inbox is read again: the dialog shows the old text. The new text arrives: the dialog
    /// closes, saying so, and no key approves the old revision; `A` shows the new one. A read that brings the same
    /// revision leaves the dialog as it is (control); a draft gone from the inbox closes it too.
    #[test]
    fn a_dialog_closes_when_its_draft_changes() {
        use crossterm::event::KeyCode;
        let approves = |app: &App| -> Vec<ShepherdOp> {
            app.effects
                .iter()
                .filter_map(|e| match e {
                    Effect::Shepherd(r) => Some(r.op.clone()),
                    _ => None,
                })
                .collect()
        };
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "comment.nudge", "Old")));
        app.handle_key(key('I'));
        app.handle_key(key('E'));
        let h = app.handover.take().unwrap();
        app.handover_done(&h, &crate::handover::Outcome::Exited(0));
        let read = *inbox_reads(&app).last().unwrap();
        // A before the read answers: the old text.
        app.handle_key(key('A'));
        let Some(crate::jobs_app::Dialog::Approve { draft: shown, .. }) = &app.dialog else {
            panic!("{:?}", app.dialog)
        };
        assert_eq!(shown.revision.as_deref(), Some("rev-Old"));
        app.dialog_view.seen_all = true;
        app.on_worker(WorkerMsg::Inbox { id: read, result: Ok(draft("d1", "comment.nudge", "New")) });
        assert!(app.dialog.is_none(), "the dialog showed a text that is no longer the draft's");
        let m = app.message.as_ref().unwrap();
        assert!(m.error, "{}", m.text);
        assert_eq!(m.text, "d1 changed while its dialog was open: nothing approved; A shows the new text");
        for k in [code(KeyCode::Enter), key('y')] {
            app.handle_key(k);
        }
        assert!(approves(&app).is_empty(), "{:?}", app.effects);
        // A again: the new text, and only it is approved.
        app.handle_key(key('A'));
        app.dialog_view.seen_all = true;
        // The same revision read again: the dialog stays.
        app.set_inbox(Ok(draft("d1", "comment.nudge", "New")));
        assert!(app.dialog.is_some() && app.dialog_view.seen_all, "control: the same draft");
        app.handle_key(key('y'));
        assert_eq!(approves(&app), [ShepherdOp::Approve { id: "d1".into(), revision: "rev-New".into() }]);
        // Gone from the inbox (applied or rejected elsewhere): closed.
        app.inbox.busy = None;
        app.set_inbox(Ok(draft("d2", "comment.nudge", "x")));
        app.handle_key(key('A'));
        app.set_inbox(Ok(draft("d3", "comment.nudge", "x")));
        assert!(app.dialog.is_none());
        assert_eq!(app.message.as_ref().unwrap().text, "d2 is no longer pending: nothing approved");
    }

    /// `A`, its confirm and `q` in one batch of events: the dashboard does not quit before the approval it confirmed has
    /// run and answered (nor while it runs: quitting would stop it half-way); `q` says so. Its answer, a failure too, is
    /// kept for the terminal after the quit. Reject waits the same way.
    #[test]
    fn quit_waits_for_a_shepherd_command() {
        use crossterm::event::KeyCode;
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "comment.nudge", "x")));
        app.handle_key(key('I'));
        app.handle_key(key('A'));
        app.dialog_view.seen_all = true;
        // One batch: the confirm, then q.
        app.handle_key(key('y'));
        app.handle_key(key('q'));
        assert!(app.effects.iter().any(|e| matches!(e, Effect::Shepherd(_))), "the approval is still dispatched");
        assert!(app.should_quit && !app.quitting(), "not before the approval has run");
        assert_eq!(app.message.as_ref().unwrap().text, "Approving d1…: quits once it finishes");
        let Some(Effect::Shepherd(req)) = app.effects.iter().find(|e| matches!(e, Effect::Shepherd(_))).cloned() else {
            panic!()
        };
        app.on_worker(WorkerMsg::Shepherd { id: req.id, op: req.op, result: Ok("Applied d1: https://x".into()) });
        assert!(app.quitting());
        assert_eq!(app.exit_note.as_deref(), Some("Applied d1: https://x"));
        // A failure, and reject.
        let mut app = self::app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "comment.nudge", "x")));
        app.handle_key(key('I'));
        app.handle_key(key('X'));
        app.handle_key(code(KeyCode::Enter));
        app.handle_key(key('q'));
        assert!(!app.quitting());
        assert_eq!(app.message.as_ref().unwrap().text, "Rejecting d1…: quits once it finishes");
        let Some(Effect::Shepherd(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
        app.on_worker(WorkerMsg::Shepherd { id: req.id, op: req.op, result: Err("gh: HTTP 502".into()) });
        assert!(app.quitting());
        assert_eq!(app.exit_note.as_deref(), Some("Not rejected d1: gh: HTTP 502"));
        // Control: nothing running, q quits at once, with no note.
        let mut app = self::app();
        app.handle_key(key('q'));
        assert!(app.quitting() && app.exit_note.is_none());
    }

    /// One focus, which the screen and the keys read alike: the text focused on a wide screen, then the terminal made
    /// narrow, shows the text full screen, and `j` scrolls it (not a hidden text behind the list); `esc` gives the
    /// keys back to the list, which shows. Narrow to wide keeps the text focused, beside the list.
    #[test]
    fn the_focus_survives_a_resize() {
        use crossterm::event::KeyCode;
        let mut app = app();
        app.set_inbox(Ok(inbox(&["c", "b", "a"])));
        app.size = (160, 45);
        app.handle_key(key('I'));
        app.handle_key(code(KeyCode::Tab));
        app.size = (80, 24);
        let screen = |app: &mut App| {
            let mut t = ratatui::Terminal::new(ratatui::backend::TestBackend::new(app.size.0, app.size.1)).unwrap();
            t.draw(|f| crate::ui::draw(f, app)).unwrap();
            let b = t.backend().buffer().clone();
            (0..b.area.height)
                .map(|y| (0..b.area.width).map(|x| b[(x, y)].symbol().to_string()).collect::<String>())
                .collect::<Vec<_>>()
                .join("\n")
        };
        let narrow = screen(&mut app);
        assert!(!narrow.contains("SHEPHERD DRAFTS"), "the text full screen, not the list: {narrow}");
        app.inbox.content_height = 30;
        app.inbox.view_height = 10;
        app.handle_key(key('j'));
        assert_eq!((app.inbox.scroll, app.inbox.selected_draft().unwrap().id.as_str()), (1, "c"), "j scrolls the text");
        app.handle_key(code(KeyCode::Esc));
        let list = screen(&mut app);
        assert!(list.contains("SHEPHERD DRAFTS"), "{list}");
        app.handle_key(key('j'));
        assert_eq!(app.inbox.selected_draft().unwrap().id, "b", "j moves the list it shows");
        // Narrow, enter: the text; wide again: still the keys' (scrolls, the list's selection stays).
        app.handle_key(code(KeyCode::Enter));
        app.size = (160, 45);
        let wide = screen(&mut app);
        assert!(wide.contains("SHEPHERD DRAFTS"), "{wide}");
        app.inbox.content_height = 30;
        app.inbox.view_height = 10;
        app.handle_key(key('j'));
        assert_eq!(app.inbox.selected_draft().unwrap().id, "b");
        assert!(app.inbox.scroll > 0);
    }

    /// `E` on a draft that posts nothing: nothing to edit; else the terminal goes to `shepherd edit <id>`.
    #[test]
    fn edit_hands_over() {
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft_with("n1", "none", r#""none""#, r#""revision":"r","preview":[]"#)));
        app.handle_key(key('I'));
        app.handle_key(key('E'));
        assert!(app.handover.is_none());
        assert_eq!(app.message.as_ref().unwrap().text, "n1 posts nothing: there is no text to edit");
        app.set_inbox(Ok(draft("d1", "comment.nudge", "x")));
        app.handle_key(key('E'));
        let h = app.handover.take().unwrap();
        assert_eq!(h.program.argv, ["gh", "pr-review", "shepherd", "edit", "d1"]);
        assert!(h.reads_inbox);
    }

    /// `X`: the reason, typed; enter rejects (in a worker), esc cancels; an empty reason is none.
    #[test]
    fn reject_asks_for_a_reason() {
        use crate::app::Mode as AppMode;
        use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
        let mut app = app();
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.set_inbox(Ok(draft("d1", "comment.nudge", "x")));
        app.handle_key(key('I'));
        app.handle_key(key('X'));
        assert_eq!(app.mode, AppMode::Reject);
        for c in "not nowx".chars() {
            app.handle_key(key(c));
        }
        app.handle_key(code(KeyCode::Backspace));
        // j and q are text here, not keys.
        assert_eq!(app.inbox.reject.as_ref().unwrap().1, "not now");
        app.handle_key(code(KeyCode::Esc));
        assert!(app.mode == AppMode::Normal && app.inbox.reject.is_none() && app.effects.is_empty());
        app.handle_key(key('X'));
        for c in " it's early ".chars() {
            app.handle_key(key(c));
        }
        app.handle_key(KeyEvent::new(KeyCode::Char('u'), KeyModifiers::CONTROL));
        for c in "it's early".chars() {
            app.handle_key(key(c));
        }
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, AppMode::Normal);
        let Some(Effect::Shepherd(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
        assert_eq!(req.op, ShepherdOp::Reject { id: "d1".into(), reason: "it's early".into() });
        app.on_worker(WorkerMsg::Shepherd { id: req.id, op: req.op, result: Ok("Rejected d1: not again".into()) });
        assert_eq!(app.message.as_ref().unwrap().text, "Rejected d1: not again");
        assert!(app.effects.iter().any(|e| matches!(e, Effect::Inbox(_))));
    }

    /// The inbox is read on start and with every status refresh, one read at a time: one asked for while one runs
    /// follows it. A failed read keeps the drafts on screen, with its error.
    #[test]
    fn the_inbox_is_read_with_the_status() {
        let mut app = app();
        app.start();
        assert_eq!(inbox_reads(&app), [1]);
        app.effects.clear();
        app.on_worker(WorkerMsg::Inbox { id: 1, result: Ok(inbox(&["a"])) });
        assert_eq!(app.inbox.count(), 1);
        app.on_worker(WorkerMsg::Status { cached: false, result: Err("down".into()) });
        app.refresh();
        assert_eq!(inbox_reads(&app), [2]);
        assert_eq!(app.effects.last(), Some(&Effect::Refresh), "the status read is the last effect");
        // Another read while it runs: after it.
        app.read_inbox();
        assert_eq!(inbox_reads(&app), [2]);
        app.effects.clear();
        app.on_worker(WorkerMsg::Inbox { id: 2, result: Err("shepherd inbox --json: exited with code 1".into()) });
        assert_eq!(inbox_reads(&app), [3]);
        assert_eq!(app.inbox.count(), 1, "the drafts read before stay");
        assert!(app.inbox.error.as_deref().is_some_and(|e| e.contains("code 1")));
        // A late answer to an older read is not taken.
        app.on_worker(WorkerMsg::Inbox { id: 2, result: Ok(inbox(&[])) });
        assert_eq!(app.inbox.count(), 1);
        app.on_worker(WorkerMsg::Inbox { id: 3, result: Ok(inbox(&["a", "b"])) });
        assert_eq!((app.inbox.count(), app.inbox.error.as_deref()), (2, None));
    }

    /// The read for something that ended at a time: the read running when it started after that end, else the next;
    /// none to wait for when the last read, answered, started after it (its inbox is there already). A read answered
    /// is never one to wait for: nothing answers it again.
    #[test]
    fn a_read_after_an_end() {
        let mut app = app();
        app.read_inbox();
        app.inbox.started_at = 100;
        assert_eq!(app.inbox_after(50), Some(1), "the running read started after the end");
        assert_eq!(app.inbox_after(150), Some(2), "it started before: the next one");
        assert!(app.inbox.again);
        app.on_worker(WorkerMsg::Inbox { id: 1, result: Ok(inbox(&[])) });
        assert_eq!(app.inbox.reading, Some(2));
        app.on_worker(WorkerMsg::Inbox { id: 2, result: Ok(inbox(&[])) });
        app.inbox.started_at = 100;
        assert_eq!(app.inbox_after(50), None, "answered, and it started after the end: its inbox now");
        assert_eq!(app.inbox_after(150), Some(3), "answered, but started before the end: a new read");
        assert_eq!(app.inbox.reading, Some(3));
        // A read that failed is no inbox to show: a new one.
        app.on_worker(WorkerMsg::Inbox { id: 3, result: Err("down".into()) });
        app.inbox.started_at = 100;
        assert_eq!(app.inbox_after(50), Some(4));
    }

    /// A restart: the dashboard's first inbox read answers before the jobs worker reports a shepherd job that ended
    /// while it was closed. The read started after that end: the toast shows at once, with the draft it made. A job
    /// that ended after the read started waits for a new read (control).
    #[test]
    fn a_shepherd_toast_after_a_restart() {
        use crate::jobs::{Job, JobKind, JobRecord, JobState};
        use crate::jobs_worker::JobsMsg;
        let job = |id: &str, started: i64, ended: i64| Job {
            record: JobRecord {
                id: id.into(),
                kind: JobKind::Shepherd,
                pr: "github.com/o/r#1".into(),
                url: String::new(),
                account: None,
                login: None,
                argv: vec!["gh".into()],
                source_preview: None,
                started_at: started,
                pid: 0,
                pgid: 0,
                proc_start: None,
                stop_requested: false,
                notified: false,
                external: false,
                has_preview: false,
            },
            state: JobState::Done,
            ended_at: Some(ended),
            last_line: None,
        };
        let mut app = app();
        app.start();
        let now = app.inbox.started_at;
        let drafted = parse_inbox(&format!(
            r#"{{"schema":1,"proposals":[{{"id":"d1","key":"github.com/o/r#1","action":"comment.loop-check",
            "state":"pending","created_at":"{}"}}]}}"#,
            crate::actions::rfc3339(now - 300)
        ))
        .unwrap();
        app.on_worker(WorkerMsg::Inbox { id: 1, result: Ok(drafted) });
        app.effects.clear();
        app.jobs_msg(JobsMsg::Jobs(vec![job("s1", now - 400, now - 200)]));
        app.jobs_msg(JobsMsg::Ended(vec!["s1".into()]));
        let toasts: Vec<&str> = app.toasts.iter().map(|t| t.toast.text.as_str()).collect();
        assert_eq!(toasts, ["Shepherd #1: 1 draft · comment.loop-check"]);
        assert!(app.inbox.awaiting.is_empty() && inbox_reads(&app).is_empty(), "{:?}", app.effects);
        // Ended after that read started: a new read, then the toast.
        app.jobs_msg(JobsMsg::Jobs(vec![job("s1", now - 400, now - 200), job("s2", now, now + 5)]));
        app.jobs_msg(JobsMsg::Ended(vec!["s2".into()]));
        assert_eq!(app.toasts.len(), 1);
        let reads = inbox_reads(&app);
        assert_eq!(reads.len(), 1);
        assert_eq!(app.inbox.awaiting, [("s2".to_string(), reads[0])]);
        app.on_worker(WorkerMsg::Inbox { id: reads[0], result: Ok(inbox(&[])) });
        assert_eq!(app.toasts.len(), 2);
    }
}
