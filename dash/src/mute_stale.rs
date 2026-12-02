//! `:mute-stale`: the stale PRs in a checklist, then the ones picked muted at once (the config's ignore list, in one
//! edit: `ignore::add_all`).
//!
//! `status` hides a PR without an update for `--stale-days` (default 30), so the list is read with `--all`: from the
//! status cache (`status --json --cached --all`, no GitHub call), or, when there is none, from GitHub (`status --json
//! --all`, with the status deadline), which the dialog says. Two groups: your stale PRs (role `author`), checked; the
//! stale PRs your review is requested on (role `reviewer`, not `author`), not checked. A PR already ignored (flag
//! `ignored`) is not listed. An account that could not be read (`ok: false`) is named, with its error: its PRs are
//! not listed. Enter asks first, then a worker adds the checked keys and the status is read again.
//! Nothing is posted on GitHub: the PRs stay open there, and `:unmute` brings any back.

use crate::actions_app::IgnoreOp;
use crate::app::{App, Effect, Mode, WorkerMsg};
use crate::jobs_app::Dialog;
use crate::model::{Label, Status, parse_time};
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum StaleGroup {
    /// Your own PRs (role `author`): checked at first.
    Yours,
    /// Your review is requested (role `reviewer`, not `author`): not checked at first.
    Requested,
}

impl StaleGroup {
    pub const ALL: [StaleGroup; 2] = [StaleGroup::Yours, StaleGroup::Requested];

    pub fn title(self) -> &'static str {
        match self {
            StaleGroup::Yours => "Your stale PRs",
            StaleGroup::Requested => "Stale review requests",
        }
    }
}

/// A stale PR, as the checklist shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StaleRow {
    pub key: String,
    pub title: String,
    pub group: StaleGroup,
    /// Days since its last update; `None` when its date is unknown.
    pub days: Option<i64>,
    pub checked: bool,
}

/// The checklist: its rows (by group, the oldest first), the cursor, and where the status came from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct StaleList {
    pub rows: Vec<StaleRow>,
    pub cursor: usize,
    /// The first line of the list on screen (written by the renderer, which keeps the cursor in view).
    pub offset: usize,
    /// Where the PRs come from: the cache, or GitHub when there was none.
    pub source: String,
    /// The accounts the read could not read, each with its error (`not_read`): their PRs are not listed.
    pub not_read: Vec<String>,
}

/// The stale PRs of `status` (read with `--all`) that are yours or ask for your review, not ignored yet; `now` in Unix
/// seconds.
pub fn stale_rows(status: &Status, now: i64) -> Vec<StaleRow> {
    let mut rows: Vec<StaleRow> = status
        .prs
        .iter()
        .filter(|p| p.label == Label::Stale && !p.flags.iter().any(|f| f == "ignored"))
        .filter_map(|p| {
            let has = |r: &str| p.roles.iter().any(|x| x == r);
            let group = if has("author") {
                StaleGroup::Yours
            } else if has("reviewer") {
                StaleGroup::Requested
            } else {
                return None;
            };
            let days = p.updated_at.as_deref().and_then(parse_time).map(|t| (now - t).max(0) / 86_400);
            Some(StaleRow {
                key: p.key.clone(),
                title: p.title.clone(),
                group,
                days,
                checked: group == StaleGroup::Yours,
            })
        })
        .collect();
    // By group, the oldest first (an unknown date last), then by key.
    rows.sort_by(|a, b| {
        a.group.cmp(&b.group).then(b.days.unwrap_or(-1).cmp(&a.days.unwrap_or(-1))).then(a.key.cmp(&b.key))
    });
    rows
}

/// The accounts of `status` that could not be read (`ok: false`: `status` exits 1 and lists the others' PRs), as
/// `login@host (error)`; the host alone when the login is unknown, without the parentheses when the error is.
pub fn not_read(status: &Status) -> Vec<String> {
    status
        .accounts
        .iter()
        .filter(|a| !a.ok)
        .map(|a| {
            let who = a.user.as_deref().map_or(a.host.clone(), |u| format!("{u}@{}", a.host));
            match a.error.as_deref().map(str::trim).filter(|e| !e.is_empty()) {
                Some(e) => format!("{who} ({})", e.lines().next().unwrap_or(e)),
                None => who,
            }
        })
        .collect()
}

impl StaleList {
    pub fn new(rows: Vec<StaleRow>, source: String) -> StaleList {
        StaleList { rows, source, ..StaleList::default() }
    }

    pub fn move_by(&mut self, delta: isize) {
        let last = self.rows.len().saturating_sub(1) as isize;
        self.cursor = (self.cursor as isize).saturating_add(delta).clamp(0, last) as usize;
    }

    /// `space`: the row under the cursor, checked or not.
    pub fn toggle(&mut self) {
        if let Some(r) = self.rows.get_mut(self.cursor) {
            r.checked = !r.checked;
        }
    }

    /// `a`: every row of the cursor's group checked, or none when all were.
    pub fn toggle_group(&mut self) {
        let Some(group) = self.rows.get(self.cursor).map(|r| r.group) else { return };
        let all = self.rows.iter().filter(|r| r.group == group).all(|r| r.checked);
        for r in self.rows.iter_mut().filter(|r| r.group == group) {
            r.checked = !all;
        }
    }

    /// The rows of `group`: (checked, all).
    pub fn count(&self, group: StaleGroup) -> (usize, usize) {
        let rows = self.rows.iter().filter(|r| r.group == group);
        (rows.clone().filter(|r| r.checked).count(), rows.count())
    }

    pub fn checked_keys(&self) -> Vec<String> {
        self.rows.iter().filter(|r| r.checked).map(|r| r.key.clone()).collect()
    }
}

/// What the worker answers to `:mute-stale`.
#[derive(Debug)]
pub enum StaleAnswer {
    /// The cache could not be read (why): GitHub is read now.
    NoCache(String),
    /// The status with `--all`; `cached`: from the cache.
    Read { cached: bool, result: Result<Status, String> },
}

/// "1 PR", "45 PRs".
pub fn prs(n: usize) -> String {
    format!("{n} PR{}", if n == 1 { "" } else { "s" })
}

fn were(n: usize) -> &'static str {
    if n == 1 { "was" } else { "were" }
}

impl App {
    /// `:mute-stale`: the worker reads the stale PRs (behind a dialog that Cancel closes), to pick the ones to mute.
    pub(crate) fn open_mute_stale(&mut self) {
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.set_dialog(Some(Dialog::Working {
            id,
            title: " Mute stale PRs ".into(),
            text: format!("Reading the stale PRs (status --json --cached --all){}", self.theme.ellipsis()),
        }));
        self.effects.push(Effect::Stale(id));
    }

    pub(crate) fn stale_answered(&mut self, id: u64, answer: StaleAnswer) {
        // Cancelled: a late answer opens nothing.
        if !matches!(&self.dialog, Some(Dialog::Working { id: current, .. }) if *current == id) {
            return;
        }
        match answer {
            StaleAnswer::NoCache(why) => {
                let text = format!(
                    "No status cache ({why}): reading GitHub (status --json --all), up to 3 minutes{}",
                    self.theme.ellipsis()
                );
                if let Some(Dialog::Working { text: t, .. }) = self.dialog.as_mut() {
                    *t = text;
                }
            }
            StaleAnswer::Read { cached, result } => {
                self.set_dialog(None);
                let status = match result {
                    Ok(s) => s,
                    Err(e) => {
                        self.warn(format!("Could not read the stale PRs: {e}"));
                        return;
                    }
                };
                let source = if !cached {
                    "There was no status cache: read from GitHub now.".to_string()
                } else if let Some(at) = status.generated_at.as_deref().and_then(parse_time) {
                    format!("From the status cache ({} ago).", crate::model::age(self.now - at))
                } else {
                    "From the status cache.".to_string()
                };
                let mut list = StaleList::new(stale_rows(&status, self.now), source);
                list.not_read = not_read(&status);
                self.mute_stale = Some(list);
                self.mode = Mode::MuteStale;
            }
        }
    }

    /// The checklist's keys: move, check, check a group, enter (asks first), esc.
    pub(crate) fn mute_stale_key(&mut self, ev: KeyEvent) {
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        let Some(list) = self.mute_stale.as_mut() else {
            self.mode = Mode::Normal;
            return;
        };
        match ev.code {
            KeyCode::Esc | KeyCode::Char('q') => self.close_mute_stale(),
            KeyCode::Enter if list.rows.is_empty() => self.close_mute_stale(),
            KeyCode::Enter => {
                let keys = list.checked_keys();
                if keys.is_empty() {
                    self.info("Nothing checked: space checks a PR, a its whole group");
                    return;
                }
                let path = self.config_path.clone().unwrap_or_default().display().to_string();
                self.set_dialog(Some(Dialog::MuteStale { keys, path, selected: 0 }));
            }
            KeyCode::Down | KeyCode::Tab | KeyCode::Char('j') => list.move_by(1),
            KeyCode::Char('n') if ctrl => list.move_by(1),
            KeyCode::Up | KeyCode::BackTab | KeyCode::Char('k') => list.move_by(-1),
            KeyCode::Char('p') if ctrl => list.move_by(-1),
            KeyCode::PageDown => list.move_by(10),
            KeyCode::PageUp => list.move_by(-10),
            KeyCode::Home | KeyCode::Char('g') => list.move_by(isize::MIN),
            KeyCode::End | KeyCode::Char('G') => list.move_by(isize::MAX),
            KeyCode::Char(' ') if !ctrl => list.toggle(),
            KeyCode::Char('a') if !ctrl => list.toggle_group(),
            _ => {}
        }
    }

    fn close_mute_stale(&mut self) {
        self.mode = Mode::Normal;
        self.mute_stale = None;
    }

    /// The confirm's Mute: the worker adds the keys, in one edit; the answer says how it went. Until it answers, a quit
    /// waits (`App::quitting`).
    pub(crate) fn mute_all(&mut self, keys: Vec<String>) {
        self.close_mute_stale();
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.muting = Some((id, keys.len()));
        self.effects.push(Effect::Ignore(crate::actions_app::IgnoreRequest { id, path, op: IgnoreOp::AddAll(keys) }));
    }

    /// The worker added `n` of `keys` (the others were there already): a refresh when the list changed. A quit asked
    /// for meanwhile goes on, unless the edit failed: the error is to be seen first.
    pub(crate) fn mute_all_answered(&mut self, id: u64, keys: &[String], result: Result<usize, String>) {
        if self.muting.is_some_and(|(m, _)| m == id) {
            self.muting = None;
        }
        if result.is_err() {
            self.should_quit = false;
        }
        match result {
            Ok(0) => self.info(format!("The {} {} in the ignore list already", prs(keys.len()), were(keys.len()))),
            Ok(n) => {
                let already = keys.len().saturating_sub(n);
                let mut text = format!("Muted {} (:unmute lists them)", prs(n));
                if already > 0 {
                    text.push_str(&format!("; {already} {} in the ignore list already", were(already)));
                }
                self.info(text);
                self.refresh_after_config();
            }
            Err(e) => self.warn(format!("Could not mute the {}: {e}", prs(keys.len()))),
        }
    }
}

/// For the worker: the status with `--all`, the cache first; GitHub when there is none, said before it is read.
/// `send` is false once nobody listens.
pub fn read_stale(source: &crate::cli::Source, id: u64, send: impl Fn(WorkerMsg) -> bool) {
    let answer = match source.status_all(true) {
        Ok(status) => StaleAnswer::Read { cached: true, result: Ok(status) },
        Err(why) => {
            if !send(WorkerMsg::Stale { id, answer: StaleAnswer::NoCache(why) }) {
                return;
            }
            StaleAnswer::Read { cached: false, result: source.status_all(false) }
        }
    };
    send(WorkerMsg::Stale { id, answer });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::parse_status;

    fn status() -> Status {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/stale/status.json");
        parse_status(&std::fs::read_to_string(path).unwrap()).unwrap()
    }

    /// The fixture's time: 2026-11-26T09:12:00Z.
    fn now() -> i64 {
        parse_time("2026-11-26T09:12:00Z").unwrap()
    }

    #[test]
    fn the_groups_from_the_status() {
        let rows = stale_rows(&status(), now());
        let keys =
            |g: StaleGroup| -> Vec<&str> { rows.iter().filter(|r| r.group == g).map(|r| r.key.as_str()).collect() };
        // Yours: author, the oldest first; an author who is also a reviewer is with yours. Not the ignored one
        // (legacy#12), nor the PR updated yesterday (widgets#823).
        assert_eq!(
            keys(StaleGroup::Yours),
            [
                "github.com/mira-dev/demo-carousel#3",
                "github.com/mira-dev/scratch#41",
                "github.com/mira-dev/scratch#42",
                "github.com/acme/widgets#512",
                "github.com/mira-dev/dotfiles#7",
                "git.example.com/platform/infra#88",
                "github.com/mira-dev/demo-forms#2",
                "github.com/acme/api#300",
                "github.com/mira-dev/scratch#43",
                "github.com/mira-dev/scratch#44",
                "github.com/mira-dev/demo-tabs#1",
                "github.com/mira-dev/demo-tabs#2",
                "github.com/acme/widgets#540",
                "github.com/mira-dev/sandbox#9",
            ]
        );
        // Requested: reviewer, not author. Not the ignored one (x#13), the one only reviewed (widgets#600), nor the
        // fresh request (api#331).
        assert_eq!(
            keys(StaleGroup::Requested),
            ["github.com/acme/api#410", "github.com/acme/docs#77", "git.example.com/platform/infra#61"]
        );
        // Yours are checked, the requests not.
        assert!(rows.iter().all(|r| r.checked == (r.group == StaleGroup::Yours)));
        assert_eq!(rows[1].days, Some(847));
        assert_eq!(rows[1].title, "Test PR, please ignore");
    }

    #[test]
    fn a_status_without_stale_prs_has_no_rows() {
        let mut s = status();
        s.prs.retain(|p| p.label != Label::Stale || p.flags.iter().any(|f| f == "ignored"));
        assert!(stale_rows(&s, now()).is_empty());
        // A date that can't be read: listed, last of its group.
        let mut s = status();
        s.prs.iter_mut().find(|p| p.key == "github.com/mira-dev/demo-carousel#3").unwrap().updated_at = None;
        let rows = stale_rows(&s, now());
        let last = rows.iter().rfind(|r| r.group == StaleGroup::Yours).unwrap();
        assert_eq!((last.key.as_str(), last.days), ("github.com/mira-dev/demo-carousel#3", None));
    }

    /// The accounts the read could not read (`ok: false`), each with its error: the list is incomplete without their
    /// PRs. Control: every account read, none.
    #[test]
    fn the_accounts_not_read() {
        let mut s = status();
        assert_eq!(
            not_read(&s),
            ["mira@git.example.com (token expired; run gh auth login --hostname git.example.com)"]
        );
        s.accounts[1].ok = false;
        s.accounts[1].user = None;
        assert_eq!(not_read(&s)[0], "github.com", "without its login or its error: the host");
        for a in &mut s.accounts {
            a.ok = true;
        }
        assert!(not_read(&s).is_empty());
    }

    #[test]
    fn toggles() {
        let mut l = StaleList::new(stale_rows(&status(), now()), String::new());
        assert_eq!((l.count(StaleGroup::Yours), l.count(StaleGroup::Requested)), ((14, 14), (0, 3)));
        l.toggle();
        assert!(!l.rows[0].checked);
        // a: the group checked when one was not, then none.
        l.toggle_group();
        assert_eq!(l.count(StaleGroup::Yours), (14, 14));
        l.toggle_group();
        assert_eq!(l.count(StaleGroup::Yours), (0, 14));
        assert_eq!(l.count(StaleGroup::Requested), (0, 3), "the other group stays");
        l.move_by(isize::MAX);
        assert_eq!(l.cursor, 16);
        l.toggle();
        assert_eq!(l.checked_keys(), ["git.example.com/platform/infra#61"]);
        l.toggle_group();
        assert_eq!(l.count(StaleGroup::Requested), (3, 3));
        l.move_by(-100);
        assert_eq!(l.cursor, 0);
        let mut empty = StaleList::default();
        empty.toggle();
        empty.toggle_group();
        empty.move_by(1);
        assert_eq!(empty.cursor, 0);
    }
}
