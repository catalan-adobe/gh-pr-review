//! Application state: the data, the list rows, the selection, focus, tabs and modes.
//!
//! The state is pure: key handling returns nothing and pushes `Effect`s (refresh, load a PR's
//! detail, a loop check) that the event loop runs in worker threads. Tests drive it without a terminal.
//! Jobs (`jobs_app.rs`) go to the jobs worker (`jobs_worker.rs`), which owns their files and processes. A PR's other
//! actions are in `actions_app.rs`: the programs that take the terminal over are left in `handover`.

use crate::actions_app::{
    BriefRequest, DeltaRequest, Detached, Handover, IgnoreAnswer, IgnoreOp, IgnoreRequest, Tools,
};
use crate::config::Config;
use crate::grouping::{self, Counts, GroupId, Grouping};
use crate::inbox_app::{InboxState, ShepherdOp, ShepherdRequest};
use crate::jobs::JobKind;
use crate::jobs::{CheckAnswer, JobList};
use crate::jobs_app::{Dialog, DialogView, JobsCtx, LogView, ToastMsg};
use crate::keys::{Action, Focus, KeyChord, Keymap, Lookup};
use crate::model::{Pr, Show, Status};
use crate::run_model::ModelRequest;
use crate::theme::Theme;
use crate::turn_reads::TurnReads;
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use nucleo_matcher::pattern::{CaseMatching, Normalization, Pattern};
use nucleo_matcher::{Matcher, Utf32Str};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

/// How the screen is split, from the terminal size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LayoutMode {
    /// 140 columns or more: list and detail side by side.
    Wide,
    /// 100 to 139 columns: detail below the list.
    Stacked,
    /// Less than 100 columns or 24 rows: list only, Enter opens the detail full screen.
    Narrow,
}

impl LayoutMode {
    pub fn for_size(width: u16, height: u16) -> LayoutMode {
        if width < 100 || height < 24 {
            LayoutMode::Narrow
        } else if width < 140 {
            LayoutMode::Stacked
        } else {
            LayoutMode::Wide
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tab {
    Overview,
    Rounds,
    Findings,
    Threads,
    Shepherd,
}

impl Tab {
    pub const ALL: [Tab; 5] = [Tab::Overview, Tab::Rounds, Tab::Findings, Tab::Threads, Tab::Shepherd];

    pub fn title(self) -> &'static str {
        match self {
            Tab::Overview => "Overview",
            Tab::Rounds => "Rounds",
            Tab::Findings => "Findings",
            Tab::Threads => "Threads",
            Tab::Shepherd => "Shepherd",
        }
    }

    fn index(self) -> usize {
        Tab::ALL.iter().position(|t| *t == self).unwrap_or(0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Normal,
    Filter,
    Palette,
    Help,
    /// `:unmute`: the ignore list, to pick the entry to remove.
    Unmute,
    /// `:mute-stale`: the stale PRs, to check the ones to mute.
    MuteStale,
    /// `m`: the one-line input for `dash.model`.
    Model,
    /// `X`: the one-line reason for rejecting a shepherd draft.
    Reject,
    /// `H`: the one-line note of a hold.
    Hold,
    /// `L`: the lanes to move the selected PR to, fuzzy-matched; or the name of a new one.
    LanePick,
    /// `:lanes`: the lanes, to rename, delete, reorder, or make one.
    Lanes,
}

/// What fills the body: the list and the detail, the Jobs view, a job's log, or the shepherd's inbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum View {
    Dashboard,
    Jobs,
    Log,
    Inbox,
}

pub use crate::grouping::ListRow;

/// The selected PR's detail, as the detail pane shows it.
#[derive(Debug, Clone)]
pub enum ShowState {
    /// Nothing read yet for the PR and its account: asked for, or about to be.
    Loading,
    /// Shared, so drawing a frame does not copy the review bodies.
    Loaded(Rc<Show>, Freshness),
    /// The last request failed, and nothing was read before.
    Failed(String),
}

/// Whether the loaded detail is still current for this PR and account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Freshness {
    Fresh,
    /// The detail is being read again, after a list refresh or a posted round.
    Updating,
    /// Reading the detail again failed, with this error.
    Stale(String),
}

/// What the app knows of one PR's detail: the last `show` that succeeded, kept while it is read again, and how the last
/// request ended.
#[derive(Debug, Clone, Default)]
pub struct DetailEntry {
    /// The last detail read, and the account it was read as.
    pub show: Option<Rc<Show>>,
    pub show_account: Option<String>,
    /// The list generation and account of the last answer, a success or a failure: the detail is answered for the
    /// current list when its generation is the app's.
    pub answered: Option<(u64, Option<String>)>,
    /// The last answer's error; none after a success.
    pub error: Option<String>,
    /// The request whose answer this is (0: none, or set by `set_show`). Requests are numbered in the order they are
    /// made, so an answer to an earlier one, which can come last (the visible and the background `show` run at once),
    /// is from an older read, and is not taken.
    pub answered_id: u64,
}

/// A `show` request whose answer is awaited.
#[derive(Debug, Clone)]
struct Pending {
    id: u64,
    key: String,
    generation: u64,
    account: Option<String>,
    /// A round posted while this read was queued or running. Let it finish, but don't use its answer.
    invalidated: bool,
}

/// Work for the event loop to run in a worker thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Effect {
    /// `status --json --cached`, then `status --json`.
    LoadInitial,
    /// `status --json`.
    Refresh,
    /// `poll --since <etags>`: whether GitHub's notifications changed.
    Poll(crate::poll_app::PollRequest),
    /// `show <PR> --json`, as the account that listed the PR.
    LoadShow(ShowRequest),
    /// `<PR> --check --json`, before a job.
    Check(CheckRequest),
    /// Read a saved preview for the confirmation dialog.
    ReadPreview { id: u64, url: String, job: String },
    /// `a`: `show --json`, then the brief in the PR's folder.
    Brief(BriefRequest),
    /// `d`: `delta <PR> --color`.
    Delta(DeltaRequest),
    /// `o`, `y`: a program detached from the terminal.
    Detached(Detached),
    /// `a`: the agent in a new tab of the terminal the dashboard runs in.
    Tab(crate::tab::TabRequest),
    /// `x`, `:unmute`, `:mute-stale`: the config's ignore list, read or edited.
    Ignore(IgnoreRequest),
    /// `:mute-stale`: `status --json --cached --all`, or `status --json --all` without a cache; the read `id`.
    Stale(u64),
    /// `gh pr-review --default-model`, at start: the model a round runs with when `dash.model` is not set.
    DefaultModel,
    /// `m`: `dash.model` saved in the config file.
    SaveModel(ModelRequest),
    /// `shepherd inbox --json`, and each draft's text: the read `id`.
    Inbox(u64),
    /// `A`, `X`: `shepherd approve` or `reject`.
    Shepherd(ShepherdRequest),
    /// `H`, `L`, `:lanes`: the config's holds and lanes, edited.
    Organize(crate::organize_app::OrganizeRequest),
    /// `:lanes`: the config's lanes, read.
    Lanes(crate::organize_app::LanesRead),
}

/// A loop check for the dialog `id`: the PR and the account that listed it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CheckRequest {
    pub id: u64,
    pub key: String,
    pub url: String,
    pub account: Option<String>,
}

/// What a `show` call is for: the PR, its URL, and the account that listed it (`-u`: status reads every account, and a
/// private PR may be readable by that one only; its rounds depend on whose reviews count too).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShowRequest {
    /// Tells the answer to this request from the answers to others.
    pub id: u64,
    pub key: String,
    pub url: String,
    pub account: Option<String>,
}

/// What a worker sends back.
#[derive(Debug)]
pub enum WorkerMsg {
    /// A local acknowledgment could not be saved.
    TurnReadsError(String),
    /// The answer to the poll `id`; `None`: nothing to poll (fixtures).
    Poll {
        id: u64,
        result: Result<Option<crate::model::Poll>, String>,
    },
    Status {
        cached: bool,
        result: Result<Status, String>,
    },
    /// The answer to the `show` request `id`.
    Show {
        id: u64,
        key: String,
        result: Result<Show, String>,
    },
    /// The answer to the loop check `id` (boxed: the decision is large, and events move often).
    Check {
        id: u64,
        result: Box<Result<CheckAnswer, String>>,
    },
    PreviewRead {
        id: u64,
        result: Result<crate::jobs::SavedPreview, String>,
    },
    /// The jobs worker.
    Jobs(crate::jobs_worker::JobsMsg),
    /// The brief for `a`, written for the PR `key`: its path.
    Brief {
        id: u64,
        key: String,
        result: Result<PathBuf, String>,
    },
    /// The delta for `d`: the private file `gh pr-review delta` printed into.
    Delta {
        id: u64,
        result: Result<PathBuf, String>,
    },
    /// A detached program ended: an error when it could not start or failed.
    Detached {
        what: String,
        result: Result<(), String>,
    },
    /// `a`'s new tab for the PR `key` is open in `place` ("a new herdr tab"), or why not.
    Tab {
        key: String,
        place: &'static str,
        result: Result<(), String>,
    },
    /// The answer to the ignore-list request `id`.
    Ignore {
        id: u64,
        op: IgnoreOp,
        result: Result<IgnoreAnswer, String>,
    },
    /// The answer to the stale PRs' read `id` (`:mute-stale`).
    Stale {
        id: u64,
        answer: crate::mute_stale::StaleAnswer,
    },
    /// What `gh pr-review --default-model` printed.
    DefaultModel(Result<String, String>),
    /// The answer to the save `id` of `dash.model` (`None`: removed).
    Model {
        id: u64,
        model: Option<String>,
        result: Result<crate::config::ModelEdit, String>,
    },
    /// The answer to the inbox read `id`.
    Inbox {
        id: u64,
        result: Result<crate::model::Inbox, String>,
    },
    /// The answer to the shepherd command `id`: the line it ended with, or why it failed.
    Shepherd {
        id: u64,
        op: ShepherdOp,
        result: Result<String, crate::cli::ShepherdFailure>,
    },
    /// The answer to the hold or lane edit `id`, and the lanes read back after it.
    Organize {
        id: u64,
        op: crate::organize::Op,
        result: Result<crate::organize::Outcome, String>,
        lanes: Result<Vec<crate::organize::LaneEntry>, String>,
    },
    /// The answer to `:lanes`' read `id`.
    Lanes {
        id: u64,
        result: Result<Vec<crate::organize::LaneEntry>, String>,
    },
}

#[derive(Debug, Clone)]
pub struct Message {
    pub text: String,
    pub error: bool,
    pub until: Option<Instant>,
}

/// A cursor on a list of `len` rows: on its last row when it is past it (0 for an empty list).
pub fn cursor_within(cursor: usize, len: usize) -> usize {
    cursor.min(len.saturating_sub(1))
}

#[derive(Debug, Clone, Default)]
pub struct DetailState {
    pub scroll: u16,
    /// The selected round in the Rounds tab.
    pub cursor: usize,
    /// The round whose review body is shown, by round number.
    pub round_view: Option<u32>,
    pub threads_unfolded: bool,
    /// Lines of content and visible height, written by the renderer to clamp scrolling.
    pub content_height: u16,
    pub view_height: u16,
}

pub struct App {
    pub config: Config,
    pub theme: Theme,
    pub keymap: Keymap,
    pub status: Option<Status>,
    pub status_error: Option<String>,
    pub refreshing: bool,
    /// Shown in the title, e.g. "fixtures" in demo mode.
    pub source_note: Option<String>,
    /// `--fixtures`: the list is read from files, so the config's holds and lanes aren't edited (a refresh wouldn't
    /// show them).
    pub fixtures: bool,
    /// Each PR's detail, by key. A status refresh keeps them: they are read again, one by one, as they are shown, and
    /// those whose rounds changed in the background (`prefetch`).
    pub shows: HashMap<String, DetailEntry>,
    /// Counts the status refreshes: a detail answered for an older one is read again.
    generation: u64,
    /// The `show` request whose answer is awaited: only its answer is taken. One at a time: each costs K + 6 GitHub
    /// calls and a CLI process tree, and browsing the list would otherwise start one per PR the selection rests on.
    /// While it runs, the selection may move: the PR selected when it answers is the one asked for next.
    in_flight: Option<Pending>,
    /// The background `show` (`prefetch`) whose answer is awaited, one at a time too. A slot of its own: the PR the
    /// selection rests on never waits for it.
    background: Option<Pending>,
    /// PRs whose rounds a refresh found changed (a job's round, anyone's), by key: their detail is read in the
    /// background, in any view, so that it is current once they are shown. Queued after the refresh, so the list does
    /// not make the answer stale at once.
    prefetch: Vec<String>,
    next_show_id: u64,
    pub rows: Vec<ListRow>,
    /// How the list is grouped (`v`), and the groups folded (`z`), for the session.
    pub grouping: Grouping,
    pub folded: HashSet<GroupId>,
    /// The PRs listed, per stage and on hold: the header's counts.
    pub counts: Counts,
    /// `i`: the label, creator, rounds, sparkline and flags on each row.
    pub show_info: bool,
    pub selected: Option<String>,
    /// The group whose header the cursor is on, a folded group's or a lane's (then no PR is selected).
    pub selected_group: Option<GroupId>,
    /// The header the cursor goes to once the rows have it: a lane's, renamed, held or taken off hold, after the status
    /// read after the edit. A move of the cursor drops it.
    pub follow: Option<GroupId>,
    pub list_offset: usize,
    pub list_height: usize,
    pub focus: Focus,
    pub tab: Tab,
    pub detail: DetailState,
    pub fullscreen: bool,
    pub mode: Mode,
    pub filter: String,
    pub palette_query: String,
    pub palette_selected: usize,
    pub help_scroll: u16,
    pub pending: Vec<KeyChord>,
    pub message: Option<Message>,
    /// Unix seconds, for "refreshed 2m ago" and ages.
    pub now: i64,
    pub size: (u16, u16),
    pub should_quit: bool,
    /// What a shepherd command that the quit waited for answered: printed on the terminal after the quit.
    pub exit_note: Option<String>,
    pub effects: Vec<Effect>,
    pub view: View,
    /// A dialog over everything: it takes the keys.
    pub dialog: Option<Dialog>,
    /// How much of the dialog's text shows, and whether all of it has.
    pub dialog_view: DialogView,
    pub jobs: JobList,
    /// The selected row of the Jobs view.
    pub jobs_selected: usize,
    pub log: Option<LogView>,
    /// Job ends on screen, newest last.
    pub toasts: Vec<ToastMsg>,
    /// Toasts waiting for room on screen, first in first out.
    pub toast_queue: VecDeque<ToastMsg>,
    /// Jobs sent to the worker whose admission is not answered yet: (job ID, PR key, kind).
    pub(crate) admitting: Vec<(String, String, JobKind)>,
    /// The queued job being taken off the queue, and its PR's number.
    pub(crate) unqueued_pr: Option<(String, String)>,
    /// The job whose log closed because it went from the list.
    pub(crate) closed_log: Option<String>,
    /// What `dash.notify` writes to the terminal on a job's end (a bell, an OSC 9): the event loop writes it.
    pub alerts: Vec<String>,
    /// The jobs folder and the CLI; `None`: no jobs (fixtures).
    pub(crate) jobs_ctx: Option<JobsCtx>,
    pub(crate) next_check_id: u64,
    /// Counts the `status --json` runs started and answered, so that a job's toast waits for one started after its end.
    pub(crate) refresh_epoch: u64,
    pub(crate) refresh_done: u64,
    /// Unix seconds: when the last `status --json` started.
    pub(crate) refresh_started_at: i64,
    /// A job ended while a refresh ran: one more after it.
    pub(crate) refresh_again: bool,
    /// Jobs whose toast waits for the status of this refresh epoch: (job ID, epoch).
    pub(crate) awaiting: Vec<(String, u64)>,
    /// A program to hand the terminal to (`a`, `w`, `d`, `e`): the event loop runs it, then calls `handover_done`.
    pub handover: Option<Handover>,
    /// `$SHELL`, `$EDITOR`, `$PAGER`, the OS and `PATH`.
    pub tools: Tools,
    /// The CLI (`GH_PR_REVIEW_BIN`'s argv): `a`, `w` and `e` run through its `session`, under the PR's locks. `None`
    /// with `--fixtures`: they run in the worktree directly.
    pub cli: Option<Vec<String>>,
    /// The CLI's state folder: the brief goes in the PR's folder there.
    pub state_root: Option<PathBuf>,
    /// The config file, whose ignore list `x` and `:unmute` edit.
    pub config_path: Option<PathBuf>,
    /// `:unmute`: the ignore list's entries, and the selected one.
    pub unmute_entries: Vec<String>,
    pub unmute_selected: usize,
    /// `:mute-stale`: the stale PRs, checked or not.
    pub mute_stale: Option<crate::mute_stale::StaleList>,
    /// The confirmed `:mute-stale` edit under way, from the confirm to the worker's answer: (its request's id, the
    /// number of keys).
    pub muting: Option<(u64, usize)>,
    /// The CLI's default model (`--default-model`): `None` while it is read.
    pub cli_model: Option<Result<String, String>>,
    /// `m`'s input, and the save under way (its request's id).
    pub model_input: String,
    pub model_saving: Option<u64>,
    /// `H`'s note, while it is typed.
    pub hold_input: Option<crate::organize_app::HoldInput>,
    /// The hold and lane edits asked for and not answered yet, by request id: a quit waits for them.
    pub organizing: Vec<u64>,
    /// `L`'s picker, and `:lanes`' list.
    pub lane_pick: Option<crate::lanes_app::LanePick>,
    pub lanes_edit: Option<crate::lanes_app::LanesEdit>,
    /// The mouse (the lane view): on or off, a press or a drag, and where the list and the detail were drawn.
    pub mouse: crate::mouse_app::MouseState,
    /// The shepherd's drafts and the Inbox view.
    pub inbox: InboxState,
    pub turn_reads: TurnReads,
    /// `dash.watch_notifications`: the polls of GitHub's notifications, and the refreshes they start.
    pub poll: crate::poll_app::PollState,
    /// The turn explicitly opened while its detail is loading. Selection changes drop this intent.
    open_turn: Option<(Option<String>, String)>,
    selected_at: Option<Instant>,
    next_refresh: Option<Instant>,
    pub(crate) matcher: Matcher,
}

impl App {
    pub fn new(config: Config, theme: Theme, keymap: Keymap) -> App {
        let mouse = crate::mouse_app::MouseState::new(config.mouse);
        App {
            config,
            theme,
            keymap,
            status: None,
            status_error: None,
            refreshing: false,
            source_note: None,
            fixtures: false,
            shows: HashMap::new(),
            generation: 0,
            in_flight: None,
            background: None,
            prefetch: Vec::new(),
            next_show_id: 1,
            rows: Vec::new(),
            grouping: Grouping::default(),
            folded: HashSet::new(),
            counts: Counts::default(),
            show_info: false,
            selected: None,
            selected_group: None,
            follow: None,
            list_offset: 0,
            list_height: 10,
            focus: Focus::List,
            tab: Tab::Overview,
            detail: DetailState::default(),
            fullscreen: false,
            mode: Mode::Normal,
            filter: String::new(),
            palette_query: String::new(),
            palette_selected: 0,
            help_scroll: 0,
            pending: Vec::new(),
            message: None,
            now: 0,
            size: (160, 45),
            should_quit: false,
            exit_note: None,
            effects: Vec::new(),
            view: View::Dashboard,
            dialog: None,
            dialog_view: DialogView::default(),
            jobs: JobList::default(),
            jobs_selected: 0,
            log: None,
            toasts: Vec::new(),
            toast_queue: VecDeque::new(),
            admitting: Vec::new(),
            unqueued_pr: None,
            closed_log: None,
            alerts: Vec::new(),
            jobs_ctx: None,
            next_check_id: 1,
            refresh_epoch: 0,
            refresh_done: 0,
            refresh_started_at: 0,
            refresh_again: false,
            awaiting: Vec::new(),
            handover: None,
            tools: Tools::default(),
            cli: None,
            state_root: None,
            config_path: None,
            unmute_entries: Vec::new(),
            unmute_selected: 0,
            mute_stale: None,
            muting: None,
            cli_model: None,
            model_input: String::new(),
            model_saving: None,
            hold_input: None,
            organizing: Vec::new(),
            lane_pick: None,
            lanes_edit: None,
            mouse,
            inbox: InboxState::default(),
            turn_reads: TurnReads::default(),
            poll: crate::poll_app::PollState::default(),
            open_turn: None,
            selected_at: None,
            next_refresh: None,
            matcher: Matcher::new(nucleo_matcher::Config::DEFAULT),
        }
    }

    /// Asks for the first paint (cache) and the first refresh.
    pub fn start(&mut self) {
        self.refreshing = true;
        self.refresh_epoch += 1;
        self.refresh_started_at = crate::jobs_app::unix_now();
        self.read_inbox();
        self.effects.push(Effect::LoadInitial);
        self.effects.push(Effect::DefaultModel);
        // The first poll takes in the notifications' ETags, with the first refresh: what comes after either changes.
        self.request_poll();
        // A `dash.model` saved before `<provider>/<model>` was asked for: it still runs the rounds; said once.
        if let Some(m) = self.config.model.as_deref().filter(|m| !crate::config::valid_model(m)) {
            self.warn(format!("dash.model {m} is not <provider>/<model>; m changes it"));
        }
    }

    pub fn layout(&self) -> LayoutMode {
        LayoutMode::for_size(self.size.0, self.size.1)
    }

    /// Whether the detail pane is on screen.
    pub fn detail_visible(&self) -> bool {
        self.layout() != LayoutMode::Narrow || self.fullscreen
    }

    pub fn info(&mut self, text: impl Into<String>) {
        self.message =
            Some(Message { text: text.into(), error: false, until: Some(Instant::now() + Duration::from_secs(5)) });
    }

    pub fn warn(&mut self, text: impl Into<String>) {
        self.message =
            Some(Message { text: text.into(), error: true, until: Some(Instant::now() + Duration::from_secs(10)) });
    }

    // ── data ────────────────────────────────────────────────────────────────

    pub fn set_status(&mut self, status: Status) {
        self.status = Some(status);
        self.rebuild();
    }

    /// Takes a PR's detail as the answer for the current list, read as the account that lists it (fixtures, tests).
    pub fn set_show(&mut self, key: &str, result: Result<Show, String>) {
        let account = self.status.as_ref().and_then(|s| s.find(key)).and_then(|p| p.account.clone());
        self.answer_show(key, self.generation, account, result);
    }

    /// A round just posted: read this PR again when shown, without waiting for the list refresh. Keep the last good
    /// detail on screen, and keep the single `show` slot occupied until any read already using it has answered.
    pub(crate) fn invalidate_show(&mut self, key: &str) {
        for (k, entry) in &mut self.shows {
            if k.eq_ignore_ascii_case(key) {
                entry.answered = None;
                entry.error = None;
            }
        }
        for pending in [self.in_flight.as_mut(), self.background.as_mut()].into_iter().flatten() {
            if pending.key.eq_ignore_ascii_case(key) {
                pending.invalidated = true;
            }
        }
    }

    /// An older read's detail, which came after a newer read's answer: it is kept only when that answer left nothing
    /// to show for its account (a failure on a PR never read as it), as the last good detail, marked `✗ stale` with
    /// that failure. The newer answer stands: its error, and whether it is current.
    fn fallback_show(&mut self, key: &str, account: Option<String>, show: Show) {
        let Some(entry) = self.shows.get_mut(key) else { return };
        let same_account = entry.answered.as_ref().is_some_and(|(_, a)| *a == account);
        if !same_account || (entry.show.is_some() && entry.show_account == account) {
            return;
        }
        entry.show = Some(Rc::new(show));
        entry.show_account = account;
        if self.selected.as_deref() == Some(key) {
            self.clamp_detail_cursor();
        }
    }

    fn answer_show(&mut self, key: &str, generation: u64, account: Option<String>, result: Result<Show, String>) {
        let entry = self.shows.entry(key.to_string()).or_default();
        match result {
            Ok(show) => {
                entry.show = Some(Rc::new(show));
                entry.show_account = account.clone();
                entry.error = None;
            }
            Err(e) => entry.error = Some(e),
        }
        entry.answered = Some((generation, account));
        // The selected PR's detail replaced: its cursor stays on a row it has.
        if self.selected.as_deref() == Some(key) {
            self.clamp_detail_cursor();
            self.acknowledge_open_turn();
        }
    }

    fn open_selected_turn(&mut self) {
        self.open_turn = self
            .selected_pr()
            .filter(|pr| self.turn_reads.unread(pr))
            .and_then(|pr| self.turn_reads.event(pr).map(|event| (pr.account.clone(), event)));
        self.acknowledge_open_turn();
    }

    fn acknowledge_open_turn(&mut self) {
        let Some((account, event)) = &self.open_turn else { return };
        if self.view != View::Dashboard || self.focus != Focus::Detail || !self.detail_visible() {
            self.open_turn = None;
            return;
        }
        // The startup cache can predate the last acknowledgment (e.g. another dashboard wrote it).
        if self.generation != 0
            && matches!(self.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh)))
            && let Some(pr) = self.status.as_ref().and_then(|s| s.find(self.selected.as_deref()?))
        {
            if &pr.account == account && self.turn_reads.event(pr).as_ref() == Some(event) {
                self.turn_reads.mark(pr, event);
            }
            self.open_turn = None;
        }
    }

    pub fn on_worker(&mut self, msg: WorkerMsg) {
        match msg {
            WorkerMsg::TurnReadsError(e) => self.warn(format!("Could not remember read turns: {e}")),
            WorkerMsg::Poll { id, result } => self.poll_answered(id, result, Instant::now()),
            WorkerMsg::Status { cached: true, result } => {
                // A missing or bad cache is not an error yet: the full refresh follows.
                if let Ok(status) = result
                    && self.status.is_none()
                {
                    self.set_status(status);
                }
            }
            WorkerMsg::Status { cached: false, result } => {
                self.refreshing = false;
                self.schedule_refresh();
                self.refresh_done = self.refresh_epoch;
                let ok = result.is_ok();
                match result {
                    Ok(status) => {
                        self.status_error = None;
                        // The detail may have changed with the list: each is read again when shown, and kept on
                        // screen until then. Those whose rounds changed are read in the background too.
                        self.queue_prefetch(&status);
                        self.generation += 1;
                        self.turn_reads.observe(&status);
                        self.set_status(status);
                    }
                    Err(e) => self.status_error = Some(e),
                }
                self.status_answered(ok);
            }
            WorkerMsg::Check { id, result } => self.check_answered(id, *result),
            WorkerMsg::PreviewRead { id, result } => self.preview_read(id, result),
            WorkerMsg::Jobs(msg) => self.jobs_msg(msg),
            WorkerMsg::DefaultModel(result) => self.default_model_read(result),
            WorkerMsg::Model { id, model, result } => self.model_saved(id, model, result),
            WorkerMsg::Inbox { id, result } => self.inbox_answered(id, result),
            WorkerMsg::Shepherd { id, op, result } => self.shepherd_answered(id, op, result),
            WorkerMsg::Stale { id, answer } => self.stale_answered(id, answer),
            WorkerMsg::Organize { id, op, result, lanes } => self.organize_answered(id, op, result, lanes),
            WorkerMsg::Lanes { id, result } => self.lanes_read(id, result),
            msg @ (WorkerMsg::Brief { .. }
            | WorkerMsg::Delta { .. }
            | WorkerMsg::Detached { .. }
            | WorkerMsg::Tab { .. }
            | WorkerMsg::Ignore { .. }) => self.actions_msg(msg),
            WorkerMsg::Show { id, key, result } => {
                // Only the awaited request can free the slot. Its answer is for the list it was asked with, and is
                // discarded if the PR has since had a round posted.
                let slot = if self.in_flight.as_ref().is_some_and(|p| p.id == id && p.key == key) {
                    &mut self.in_flight
                } else {
                    &mut self.background
                };
                if slot.as_ref().is_some_and(|p| p.id == id && p.key == key)
                    && let Some(p) = slot.take()
                    && !p.invalidated
                {
                    if self.shows.get(&key).is_none_or(|e| e.answered_id < id) {
                        self.answer_show(&key, p.generation, p.account, result);
                        if let Some(entry) = self.shows.get_mut(&key) {
                            entry.answered_id = id;
                        }
                    } else if let Ok(show) = result {
                        self.fallback_show(&key, p.account, show);
                    }
                }
            }
        }
    }

    fn schedule_refresh(&mut self) {
        let minutes = self.config.refresh_minutes.max(0.1);
        self.next_refresh = Some(Instant::now() + Duration::from_secs_f64(minutes * 60.0));
    }

    pub fn refresh(&mut self) {
        if self.refreshing {
            self.info("Already refreshing");
            return;
        }
        self.start_refresh();
    }

    /// A status read, and an inbox read with it.
    pub(crate) fn start_refresh(&mut self) {
        self.read_inbox();
        self.refreshing = true;
        self.refresh_epoch += 1;
        self.refresh_started_at = crate::jobs_app::unix_now();
        self.effects.push(Effect::Refresh);
    }

    /// Runs time-based work: message and toast expiry, the periodic refresh, loading the selected detail, the jobs.
    pub fn tick(&mut self, now: Instant) {
        if self.message.as_ref().and_then(|m| m.until).is_some_and(|u| now >= u) {
            self.message = None;
        }
        self.toasts.retain(|t| now < t.until);
        self.present_toasts(now);
        if !self.refreshing && self.next_refresh.is_some_and(|t| now >= t) {
            self.refresh();
        }
        self.poll_tick(now);
        self.request_show(now, Duration::from_millis(150));
    }

    /// Loads the visible PR's detail once the selection has settled, and no other `show` is running (`in_flight`);
    /// and the next detail of `prefetch` when no background `show` is running.
    pub fn request_show(&mut self, now: Instant, settle: Duration) {
        self.request_visible_show(now, settle);
        self.request_background_show();
    }

    fn request_visible_show(&mut self, now: Instant, settle: Duration) {
        if self.view != View::Dashboard || !self.detail_visible() {
            return;
        }
        if self.selected_at.is_some_and(|t| now.duration_since(t) < settle) {
            return;
        }
        let Some(pr) = self.selected_pr() else { return };
        // Asked already, or answered for this list and account (a failure is retried on the next invalidation), or
        // being read in the background for this list and account: its answer will do.
        if self.in_flight.is_some() || self.answered_now(pr) || self.reading_in_background(pr) {
            return;
        }
        let req = ShowRequest { id: 0, key: pr.key.clone(), url: pr.url.clone(), account: pr.account.clone() };
        self.in_flight = Some(self.send_show(req));
    }

    /// The next PR of `prefetch` still on the list whose detail is not current, read in the background.
    fn request_background_show(&mut self) {
        while self.background.is_none() && !self.prefetch.is_empty() {
            let key = self.prefetch.remove(0);
            let Some(pr) = self.status.as_ref().and_then(|s| s.find(&key)) else { continue };
            // The visible `show` of this PR, for this list and account, will do; one asked before is read again.
            let reading = self.in_flight.as_ref().is_some_and(|p| {
                p.key == key && p.generation == self.generation && p.account == pr.account && !p.invalidated
            });
            if self.answered_now(pr) || reading {
                continue;
            }
            let req = ShowRequest { id: 0, key, url: pr.url.clone(), account: pr.account.clone() };
            self.background = Some(self.send_show(req));
        }
    }

    /// Whether the PR's detail was answered for this list and the account that lists it.
    fn answered_now(&self, pr: &Pr) -> bool {
        let answered = self.shows.get(&pr.key).and_then(|e| e.answered.as_ref());
        answered.is_some_and(|(g, a)| *g == self.generation && *a == pr.account)
    }

    /// Whether the background `show` reads the PR for this list and the account that lists it.
    fn reading_in_background(&self, pr: &Pr) -> bool {
        self.background.as_ref().is_some_and(|p| {
            p.key == pr.key && p.generation == self.generation && p.account == pr.account && !p.invalidated
        })
    }

    /// Queues the detail of each PR whose rounds differ in `status` from the list on screen: a round posted since (by a
    /// job, or by anyone). It is read as the account that lists it now, which the round can change (a PR of one
    /// account that another reviews). A PR new to the list is read when it is shown.
    fn queue_prefetch(&mut self, status: &Status) {
        let Some(old) = self.status.as_ref() else { return };
        let changed: Vec<String> = status
            .prs
            .iter()
            .filter(|pr| old.find(&pr.key).is_some_and(|o| !crate::model::same_rounds(&o.rounds, &pr.rounds)))
            .map(|pr| pr.key.clone())
            .filter(|key| !self.prefetch.contains(key))
            .collect();
        self.prefetch.extend(changed);
    }

    /// Asks for a `show`, and returns what its answer is awaited as.
    fn send_show(&mut self, mut req: ShowRequest) -> Pending {
        req.id = self.next_show_id;
        self.next_show_id += 1;
        let pending = Pending {
            id: req.id,
            key: req.key.clone(),
            generation: self.generation,
            account: req.account.clone(),
            invalidated: false,
        };
        self.effects.push(Effect::LoadShow(req));
        pending
    }

    pub fn selected_pr(&self) -> Option<&Pr> {
        let key = self.selected.as_deref()?;
        self.status.as_ref()?.find(key)
    }

    /// The selected PR's detail: the last one read for it and its account, and whether it is the current list's.
    pub fn selected_show(&self) -> Option<ShowState> {
        let pr = self.selected_pr()?;
        let entry = self.shows.get(&pr.key);
        let show = entry.and_then(|e| e.show.clone().filter(|_| e.show_account == pr.account));
        let answered = entry.and_then(|e| e.answered.as_ref());
        let current = answered.is_some_and(|(g, a)| *g == self.generation && *a == pr.account);
        let error = entry.and_then(|e| e.error.clone()).filter(|_| answered.is_some_and(|(_, a)| *a == pr.account));
        Some(match (show, error) {
            (Some(show), None) if current => ShowState::Loaded(show, Freshness::Fresh),
            (Some(show), Some(e)) if current => ShowState::Loaded(show, Freshness::Stale(e)),
            (Some(show), _) => ShowState::Loaded(show, Freshness::Updating),
            (None, Some(e)) if current => ShowState::Failed(e),
            (None, _) => ShowState::Loading,
        })
    }

    pub fn pr(&self, index: usize) -> Option<&Pr> {
        self.status.as_ref()?.prs.get(index)
    }

    // ── list ────────────────────────────────────────────────────────────────

    /// Whether a PR matches the fuzzy filter. Every word of the query must match inside one
    /// field (repo and number, title, author, label, stage, next action or lane), so letters spread over several fields
    /// do not count.
    pub fn matches(matcher: &mut Matcher, pattern: &Pattern, pr: &Pr) -> bool {
        let r = pr.pr_ref();
        let fields = [
            format!("{}/{}#{}", r.owner, r.repo, r.number),
            pr.title.clone(),
            pr.author.clone(),
            pr.verb().to_string(),
            pr.lane.clone().unwrap_or_default(),
        ];
        let names = [pr.label.name(), pr.stage().name()];
        let mut buf = Vec::new();
        pattern.atoms.iter().all(|atom| {
            let mut hits = fields.iter().map(String::as_str).chain(names);
            // A negative atom (`!word`) scores when its field does not hold the word: then it
            // must hold for every field, not for one.
            if atom.negative {
                hits.all(|f| atom.score(Utf32Str::new(f, &mut buf), matcher).is_some())
            } else {
                hits.any(|f| atom.score(Utf32Str::new(f, &mut buf), matcher).is_some())
            }
        })
    }

    /// Groups, sorts and filters the PRs into list rows, and keeps the selection.
    pub fn rebuild(&mut self) {
        let Some(status) = &self.status else {
            self.rows.clear();
            self.counts = Counts::default();
            return;
        };
        let pattern = Pattern::parse(self.filter.trim(), CaseMatching::Ignore, Normalization::Smart);
        let filtering = !self.filter.trim().is_empty();
        let listed: Vec<usize> = (0..status.prs.len())
            .filter(|i| !filtering || Self::matches(&mut self.matcher, &pattern, &status.prs[*i]))
            .collect();
        self.counts = Counts::of(&status.prs, &listed);
        // The groups that may hold the selected PR, folded, when the filter lists it: its own, and ON HOLD for a held
        // PR (a held lane's, in the lane view, is in ON HOLD).
        let selected = self.selected.as_deref().and_then(|k| status.prs.iter().position(|p| p.key == k));
        let ancestors: Vec<GroupId> = selected
            .filter(|i| listed.contains(i))
            .map(|i| &status.prs[i])
            .map(|pr| [Some(GroupId::of(pr, self.grouping)), pr.is_held().then_some(GroupId::OnHold)])
            .into_iter()
            .flatten()
            .flatten()
            .collect();
        self.rows = grouping::rows(status, &listed, self.grouping, &self.folded);
        if let Some(row) = self.follow.as_ref().and_then(|id| self.row_of_group(id)).filter(|r| self.is_selectable(*r))
        {
            self.follow = None;
            self.select_row(Some(row));
        }
        if self.selected_row().is_none() {
            // The selected PR listed, its group folded: its header; else the first row.
            let folded_header =
                ancestors.iter().filter_map(|id| self.row_of_group(id)).find(|r| self.is_folded_header(*r));
            let row = folded_header.or_else(|| self.selectable_rows().first().copied());
            self.select_row(row);
        }
    }

    fn is_folded_header(&self, row: usize) -> bool {
        matches!(self.rows.get(row), Some(ListRow::Header(h)) if h.folded)
    }

    pub(crate) fn is_selectable(&self, row: usize) -> bool {
        match self.rows.get(row) {
            Some(ListRow::Pr(_)) => true,
            Some(ListRow::Header(h)) => h.selectable(),
            None => false,
        }
    }

    /// The group of a row: a header's, or a PR's in the view.
    pub(crate) fn group_of_row(&self, row: usize) -> Option<GroupId> {
        match self.rows.get(row)? {
            ListRow::Header(h) => Some(h.id.clone()),
            ListRow::Pr(i) => Some(GroupId::of(self.pr(*i)?, self.grouping)),
        }
    }

    /// Whether a group starts at the row: a header, or the first of ON HOLD's own PRs, after the held lanes' (the lane
    /// view).
    fn starts_group(&self, row: usize) -> bool {
        match self.rows.get(row) {
            Some(ListRow::Header(..)) => true,
            Some(ListRow::Pr(_)) => row > 0 && self.group_of_row(row - 1) != self.group_of_row(row),
            None => false,
        }
    }

    /// `v`: the repository view or the lane view, for the session. The selected PR stays selected; on a header, the
    /// cursor goes to the first row (but on ON HOLD's, which both views have).
    fn toggle_view(&mut self) {
        self.follow = None;
        self.grouping = self.grouping.toggled();
        self.rebuild();
    }

    fn row_key(&self, row: usize) -> Option<&str> {
        match self.rows.get(row)? {
            ListRow::Pr(i) => Some(self.pr(*i)?.key.as_str()),
            ListRow::Header(..) => None,
        }
    }

    pub(crate) fn row_of_key(&self, key: &str) -> Option<usize> {
        (0..self.rows.len()).find(|r| self.row_key(*r) == Some(key))
    }

    /// The header of the group `id`.
    pub(crate) fn row_of_group(&self, id: &GroupId) -> Option<usize> {
        self.rows.iter().position(|r| matches!(r, ListRow::Header(h) if h.id == *id))
    }

    /// The row the cursor is on: the selected PR's, or a header (a folded group's, a lane's).
    pub fn selected_row(&self) -> Option<usize> {
        match &self.selected_group {
            Some(id) => self.row_of_group(id).filter(|r| self.is_selectable(*r)),
            None => self.row_of_key(self.selected.as_deref()?),
        }
    }

    /// The group whose header the cursor is on.
    pub fn selected_header(&self) -> Option<&grouping::Head> {
        match self.rows.get(self.selected_row()?)? {
            ListRow::Header(h) => Some(h),
            ListRow::Pr(_) => None,
        }
    }

    /// The rows the cursor goes to: the PRs, the headers of folded groups (their PRs are not listed), and the lanes'.
    fn selectable_rows(&self) -> Vec<usize> {
        (0..self.rows.len()).filter(|r| self.is_selectable(*r)).collect()
    }

    pub(crate) fn select_row(&mut self, row: Option<usize>) {
        let group = match row.and_then(|r| self.rows.get(r)) {
            Some(ListRow::Header(h)) => Some(h.id.clone()),
            _ => None,
        };
        let key = row.and_then(|r| self.row_key(r)).map(str::to_string);
        if key != self.selected {
            self.selected = key;
            self.open_turn = None;
            self.detail = DetailState::default();
            self.selected_at = Some(Instant::now());
        }
        self.selected_group = group;
    }

    /// Moves the selection by `delta` rows, clamped.
    pub(crate) fn move_by(&mut self, delta: isize) {
        self.follow = None;
        let rows = self.selectable_rows();
        if rows.is_empty() {
            return;
        }
        let cur = self.selected_row().and_then(|r| rows.iter().position(|p| *p == r)).unwrap_or(0);
        let next = (cur as isize + delta).clamp(0, rows.len() as isize - 1) as usize;
        self.select_row(Some(rows[next]));
    }

    /// `[`, `]`: the first row of the previous or next group, its header when the cursor stops there.
    fn move_to_group(&mut self, forward: bool) {
        self.follow = None;
        let starts: Vec<usize> = (0..self.rows.len()).filter(|r| self.starts_group(*r)).collect();
        let cur = self.selected_row().unwrap_or(0);
        let current = starts.iter().rev().find(|s| **s <= cur).copied();
        // A group whose first row is the cursor's (ON HOLD's is its first held lane's header) is passed over.
        let target = if forward {
            starts.iter().filter(|s| **s > cur).find_map(|s| self.first_row_of_group(*s))
        } else {
            let before = starts.iter().rev().filter(|s| current.is_some_and(|c| **s < c));
            before.filter_map(|s| self.first_row_of_group(*s)).find(|r| *r < cur)
        };
        if let Some(row) = target {
            self.select_row(Some(row));
        }
    }

    /// The row the cursor goes to in the group that starts at `start`: the first it stops on (the header of a folded
    /// group or a lane, else its first PR).
    fn first_row_of_group(&self, start: usize) -> Option<usize> {
        (start..self.rows.len()).find(|r| self.is_selectable(*r))
    }

    /// `z`: folds the group under the cursor (a header's, or the selected PR's), the cursor on its header; on a folded
    /// header, unfolds it, the cursor on its first row. Remembered for the session.
    fn toggle_fold(&mut self) {
        self.follow = None;
        let Some(id) = self.selected_row().and_then(|r| self.group_of_row(r)) else { return };
        if !self.folded.remove(&id) {
            self.folded.insert(id.clone());
        }
        self.selected_group = None;
        self.rebuild();
        if let Some(row) = self.row_of_group(&id).and_then(|r| self.first_row_of_group(r)) {
            self.select_row(Some(row));
        }
    }

    /// `i`: the label, creator, rounds, sparkline and flags on each row, or not.
    fn toggle_info(&mut self) {
        self.show_info = !self.show_info;
    }

    /// Keeps the selected row in view; called by the renderer with the list height.
    pub fn scroll_list_into_view(&mut self, height: usize) {
        self.list_height = height.max(1);
        let Some(sel) = self.selected_row() else {
            self.list_offset = 0;
            return;
        };
        // Show the group header above the first PR of a group.
        let top = if sel > 0 && matches!(self.rows[sel - 1], ListRow::Header(..)) { sel - 1 } else { sel };
        if top < self.list_offset {
            self.list_offset = top;
        }
        // The selected row on the last line at most: the first row from which the lines up to it fit.
        self.list_offset = self.list_offset.max(self.first_fitting(sel));
        // No room below the last row, as far as the top line, never blank, allows: one line may stay empty.
        self.list_offset = self.list_offset.min(self.first_fitting(self.rows.len().saturating_sub(1)));
    }

    /// The first row from which the rows up to `last` fit in the list's height (their blank lines too, but the top's):
    /// counted back from `last`, within the height, not over the whole list.
    fn first_fitting(&self, last: usize) -> usize {
        let mut first = last;
        let mut used = 1;
        while first > 0 {
            let more = 1 + usize::from(self.gap_before(first));
            if used + more > self.list_height {
                break;
            }
            used += more;
            first -= 1;
        }
        first
    }

    /// Whether a blank line is drawn above the row `row`: a group's header, but not a held lane's sub-header right
    /// under ON HOLD's (it belongs to it). The top line of the list is never blank (`visible_lines`).
    pub fn gap_before(&self, row: usize) -> bool {
        match self.rows.get(row) {
            Some(ListRow::Header(head)) => {
                row > 0
                    && !(matches!(head.id, GroupId::HeldLane(_))
                        && matches!(self.rows.get(row - 1), Some(ListRow::Header(h)) if h.id == GroupId::OnHold))
            }
            _ => false,
        }
    }

    /// The lines the list shows in `height` lines from its offset, with the drag's marker after the row `marker`.
    pub fn list_lines(&self, height: usize, marker: Option<usize>) -> Vec<crate::mouse_app::ListLine> {
        crate::mouse_app::visible_lines(self.rows.len(), self.list_offset, height, marker, |r| self.gap_before(r))
    }

    // ── keys ────────────────────────────────────────────────────────────────

    /// The focus keys are looked up for: the Jobs view and the log have theirs, the inbox its own.
    pub fn key_focus(&self) -> Focus {
        match self.view {
            View::Dashboard => self.focus,
            View::Jobs | View::Log => Focus::Jobs,
            View::Inbox => Focus::Inbox,
        }
    }

    pub fn handle_key(&mut self, ev: KeyEvent) {
        if self.mouse_key(&ev) {
            return;
        }
        // Over a dialog too: `m` in the `r`/`p` dialog.
        if self.mode == Mode::Model {
            self.model_key(ev);
            return;
        }
        if self.mode == Mode::Reject {
            self.reject_key(ev);
            return;
        }
        if self.mode == Mode::Hold {
            self.hold_note_key(ev);
            return;
        }
        if self.dialog.is_some() {
            self.dialog_key(ev);
            return;
        }
        match self.mode {
            Mode::Filter => self.filter_key(ev),
            Mode::Palette => self.palette_key(ev),
            Mode::Help => self.help_key(ev),
            Mode::Unmute => self.unmute_key(ev),
            Mode::MuteStale => self.mute_stale_key(ev),
            Mode::LanePick => self.lane_pick_key(ev),
            Mode::Lanes => self.lanes_key(ev),
            Mode::Model | Mode::Reject | Mode::Hold => {}
            Mode::Normal => {
                let chord = KeyChord::from_event(&ev);
                self.pending.push(chord);
                let focus = self.key_focus();
                match self.keymap.lookup(&self.pending, focus) {
                    Lookup::Action(a) => {
                        self.pending.clear();
                        self.dispatch(a);
                    }
                    Lookup::Pending => {}
                    Lookup::None => {
                        // A dead prefix: try the last key alone (`g` then `j` is `j`).
                        self.pending.clear();
                        if let Lookup::Action(a) = self.keymap.lookup(&[chord], focus) {
                            self.dispatch(a);
                        }
                    }
                }
            }
        }
    }

    pub fn dispatch(&mut self, action: Action) {
        use Action::*;
        // Global: the Jobs view, a log and the inbox would take them as theirs, and do nothing.
        if let MouseOn | MouseOff = action {
            return self.set_mouse(action == MouseOn);
        }
        let taken = match self.view {
            View::Jobs | View::Log => self.dispatch_jobs_view(action),
            View::Inbox => self.dispatch_inbox_view(action),
            View::Dashboard => false,
        };
        if taken {
            return;
        }
        let in_detail = self.focus == Focus::Detail && self.detail_visible();
        match action {
            MoveDown if in_detail => self.detail_move(1),
            MoveUp if in_detail => self.detail_move(-1),
            HalfPageDown if in_detail => self.detail_move((self.detail.view_height / 2).max(1) as isize),
            HalfPageUp if in_detail => self.detail_move(-((self.detail.view_height / 2).max(1) as isize)),
            First if in_detail => self.detail_move(isize::MIN / 2),
            Last if in_detail => self.detail_move(isize::MAX / 2),
            MoveDown => self.move_by(1),
            MoveUp => self.move_by(-1),
            HalfPageDown => self.move_by((self.list_height / 2).max(1) as isize),
            HalfPageUp => self.move_by(-((self.list_height / 2).max(1) as isize)),
            First => self.move_by(isize::MIN / 2),
            Last => self.move_by(isize::MAX / 2),
            PrevGroup => self.move_to_group(false),
            NextGroup => self.move_to_group(true),
            Fold => self.toggle_fold(),
            Info => self.toggle_info(),
            LaneView => self.toggle_view(),
            Hold => self.hold_key(),
            MoveToLane => self.lane_key(),
            Lanes => self.open_lanes(),
            MouseOn | MouseOff => {}
            FocusNext | FocusPrev => self.toggle_focus(),
            TabOverview => self.set_tab(Tab::Overview),
            TabRounds => self.set_tab(Tab::Rounds),
            TabFindings => self.set_tab(Tab::Findings),
            TabThreads => self.set_tab(Tab::Threads),
            TabShepherd => self.set_tab(Tab::Shepherd),
            PrevTab | NextTab if self.selected.is_none() => {}
            PrevTab => self.set_tab(Tab::ALL[(self.tab.index() + 4) % 5]),
            NextTab => self.set_tab(Tab::ALL[(self.tab.index() + 1) % 5]),
            Open => self.open(),
            Back => self.back(),
            Filter => self.mode = Mode::Filter,
            Palette => {
                self.mode = Mode::Palette;
                self.palette_query.clear();
                self.palette_selected = 0;
            }
            Help => {
                self.mode = Mode::Help;
                self.help_scroll = 0;
            }
            Refresh => self.refresh(),
            Quit => self.quit(),
            SetModel => self.open_model_input(),
            RunRound => self.start_job_dialog(crate::jobs::JobKind::Round),
            Preview => self.start_job_dialog(crate::jobs::JobKind::Preview),
            Jobs => self.open_jobs_view(),
            Inbox => self.open_inbox(),
            Shepherd => self.run_shepherd(),
            ApproveDraft => self.approve_draft(),
            EditDraft => self.edit_draft(),
            RejectDraft => self.ask_reject(),
            StopJob => {
                let job = self.selected_pr().and_then(|p| self.jobs.active_for(&p.key)).map(|j| j.id().to_string());
                match job {
                    Some(id) => self.ask_stop(&id),
                    None => self.info("No job for this PR"),
                }
            }
            ClearJobs => self.clear_finished(),
            FollowLog => self.info("Follow is for a job's log: J, then enter"),
            PostPreview => self.info("Read or post a saved preview from Jobs: J, then select the preview"),
            AskAgent => self.ask_agent(),
            Worktree => self.open_shell(),
            Delta => self.show_delta(),
            EditFinding => self.edit_finding(),
            OpenBrowser => self.open_browser(),
            CopyUrl => self.copy_url(),
            Mute => self.ask_mute(),
            Unmute => self.open_unmute(),
            MuteStale => self.open_mute_stale(),
        }
        if self.view != View::Dashboard || self.focus != Focus::Detail || !self.detail_visible() {
            self.open_turn = None;
        } else if matches!(
            action,
            Open | FocusNext
                | FocusPrev
                | TabOverview
                | TabRounds
                | TabFindings
                | TabThreads
                | TabShepherd
                | PrevTab
                | NextTab
        ) {
            self.open_selected_turn();
        }
    }

    fn open_fullscreen_if_narrow(&mut self) {
        if self.layout() == LayoutMode::Narrow && !self.fullscreen && self.selected.is_some() {
            self.fullscreen = true;
            self.focus = Focus::Detail;
        }
    }

    fn toggle_focus(&mut self) {
        if self.layout() == LayoutMode::Narrow {
            if self.fullscreen {
                self.fullscreen = false;
                self.focus = Focus::List;
            } else {
                self.open_fullscreen_if_narrow();
            }
            return;
        }
        self.focus = match self.focus {
            Focus::List if self.selected.is_some() => Focus::Detail,
            _ => Focus::List,
        };
    }

    fn set_tab(&mut self, tab: Tab) {
        if tab != self.tab {
            self.tab = tab;
            let unfolded = self.detail.threads_unfolded;
            self.detail = DetailState { threads_unfolded: unfolded, ..DetailState::default() };
        }
        self.open_fullscreen_if_narrow();
    }

    fn open(&mut self) {
        if self.selected.is_none() {
            return;
        }
        if self.focus == Focus::List || !self.detail_visible() {
            self.focus = Focus::Detail;
            self.open_fullscreen_if_narrow();
            return;
        }
        match self.tab {
            Tab::Rounds if self.detail.round_view.is_none() => {
                let round = self.round_numbers().get(self.detail.cursor).copied();
                if let Some(r) = round {
                    self.detail.round_view = Some(r);
                    self.detail.scroll = 0;
                }
            }
            Tab::Threads => {
                self.detail.threads_unfolded = !self.detail.threads_unfolded;
            }
            Tab::Findings => self.edit_finding(),
            _ => {}
        }
    }

    fn back(&mut self) {
        self.pending.clear();
        if self.detail.round_view.is_some() {
            self.detail.round_view = None;
            self.detail.scroll = 0;
        } else if self.fullscreen {
            self.fullscreen = false;
            self.focus = Focus::List;
        } else if self.focus == Focus::Detail {
            self.focus = Focus::List;
        } else if !self.filter.is_empty() {
            self.filter.clear();
            self.rebuild();
        }
    }

    /// Round numbers of the selected PR, oldest first: from the detail when loaded (none when it has none), else the
    /// list's summaries.
    pub fn round_numbers(&self) -> Vec<u32> {
        if let Some(ShowState::Loaded(show, _)) = self.selected_show() {
            return show.rounds.iter().map(|r| r.round).collect();
        }
        self.selected_pr().map(|p| p.rounds.iter().map(|r| r.round).collect()).unwrap_or_default()
    }

    /// How many findings the Findings tab lists for the selected PR (its cursor's range).
    pub fn finding_count(&self) -> usize {
        match self.selected_show() {
            Some(ShowState::Loaded(show, _)) => {
                show.latest_code_review().map_or(0, |r| crate::model::listed_findings(r).len())
            }
            _ => 0,
        }
    }

    /// The finding the Findings tab's cursor is on, as drawn and as `e` opens it: the cursor, within the list.
    pub fn finding_cursor(&self) -> usize {
        cursor_within(self.detail.cursor, self.finding_count())
    }

    /// The rows the detail's cursor moves over in this tab: the rounds, or the findings.
    fn cursor_rows(&self) -> Option<usize> {
        match self.tab {
            Tab::Rounds if self.detail.round_view.is_none() => Some(self.round_numbers().len()),
            Tab::Findings => Some(self.finding_count()),
            _ => None,
        }
    }

    /// Keeps the detail's cursor on a row of this tab's list (a new detail may list fewer).
    fn clamp_detail_cursor(&mut self) {
        if let Some(n) = self.cursor_rows() {
            self.detail.cursor = cursor_within(self.detail.cursor, n);
        }
    }

    pub(crate) fn detail_move(&mut self, delta: isize) {
        let cursor_over = self.cursor_rows();
        if let Some(n) = cursor_over {
            if n > 0 {
                self.detail.cursor = (self.detail.cursor as isize + delta).clamp(0, n as isize - 1) as usize;
            }
            return;
        }
        let max = self.detail.content_height.saturating_sub(self.detail.view_height) as isize;
        self.detail.scroll = (self.detail.scroll as isize + delta).clamp(0, max.max(0)) as u16;
    }

    fn filter_key(&mut self, ev: KeyEvent) {
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        match ev.code {
            KeyCode::Esc => {
                self.filter.clear();
                self.mode = Mode::Normal;
                self.rebuild();
            }
            KeyCode::Enter => self.mode = Mode::Normal,
            KeyCode::Down | KeyCode::Tab => self.move_by(1),
            KeyCode::Up | KeyCode::BackTab => self.move_by(-1),
            KeyCode::Char('n') if ctrl => self.move_by(1),
            KeyCode::Char('p') if ctrl => self.move_by(-1),
            KeyCode::Char('u') if ctrl => {
                self.filter.clear();
                self.rebuild();
            }
            KeyCode::Backspace => {
                if self.filter.pop().is_none() {
                    self.mode = Mode::Normal;
                }
                self.rebuild();
            }
            KeyCode::Char(c) if !ctrl => {
                self.filter.push(c);
                self.rebuild();
            }
            _ => {}
        }
    }

    /// The palette's actions for the current query, best match first.
    pub fn palette_items(&mut self) -> Vec<Action> {
        let all: Vec<Action> = Action::ALL.to_vec();
        let q = self.palette_query.trim();
        if q.is_empty() {
            return all;
        }
        let pattern = Pattern::parse(q, CaseMatching::Ignore, Normalization::Smart);
        let mut buf = Vec::new();
        let mut scored: Vec<(u32, usize, Action)> = all
            .into_iter()
            .enumerate()
            .filter_map(|(i, a)| {
                // `mute_stale` matches `:mute-stale` too.
                let hay = format!("{} {} {}", a.title(), a.name(), a.name().replace('_', "-"));
                pattern.score(Utf32Str::new(&hay, &mut buf), &mut self.matcher).map(|s| (s, i, a))
            })
            .collect();
        scored.sort_by(|x, y| y.0.cmp(&x.0).then(x.1.cmp(&y.1)));
        scored.into_iter().map(|s| s.2).collect()
    }

    fn palette_key(&mut self, ev: KeyEvent) {
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        let n = self.palette_items().len();
        match ev.code {
            KeyCode::Esc => self.mode = Mode::Normal,
            KeyCode::Enter => {
                let items = self.palette_items();
                self.mode = Mode::Normal;
                if let Some(a) = items.get(self.palette_selected).copied() {
                    self.dispatch(a);
                }
            }
            KeyCode::Down | KeyCode::Tab => {
                self.palette_selected = (self.palette_selected + 1).min(n.saturating_sub(1))
            }
            KeyCode::Up | KeyCode::BackTab => self.palette_selected = self.palette_selected.saturating_sub(1),
            KeyCode::Char('n') if ctrl => self.palette_selected = (self.palette_selected + 1).min(n.saturating_sub(1)),
            KeyCode::Char('p') if ctrl => self.palette_selected = self.palette_selected.saturating_sub(1),
            KeyCode::Backspace => {
                self.palette_query.pop();
                self.palette_selected = 0;
            }
            KeyCode::Char(c) if !ctrl => {
                self.palette_query.push(c);
                self.palette_selected = 0;
            }
            _ => {}
        }
    }

    /// `:unmute`'s list: move, enter removes the entry, esc closes.
    fn unmute_key(&mut self, ev: KeyEvent) {
        let n = self.unmute_entries.len();
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        match ev.code {
            KeyCode::Esc | KeyCode::Char('q') => self.mode = Mode::Normal,
            KeyCode::Enter => {
                self.mode = Mode::Normal;
                if let Some(entry) = self.unmute_entries.get(self.unmute_selected).cloned() {
                    self.unmute(&entry);
                }
            }
            KeyCode::Down | KeyCode::Tab | KeyCode::Char('j') => {
                self.unmute_selected = (self.unmute_selected + 1).min(n.saturating_sub(1))
            }
            KeyCode::Char('n') if ctrl => self.unmute_selected = (self.unmute_selected + 1).min(n.saturating_sub(1)),
            KeyCode::Up | KeyCode::BackTab | KeyCode::Char('k') => {
                self.unmute_selected = self.unmute_selected.saturating_sub(1)
            }
            KeyCode::Char('p') if ctrl => self.unmute_selected = self.unmute_selected.saturating_sub(1),
            _ => {}
        }
    }

    fn help_key(&mut self, ev: KeyEvent) {
        let chord = KeyChord::from_event(&ev);
        let action = match self.keymap.lookup(&[chord], Focus::List) {
            Lookup::Action(a) => Some(a),
            _ => None,
        };
        match (ev.code, action) {
            (KeyCode::Esc | KeyCode::Char('q'), _) | (_, Some(Action::Help | Action::Back | Action::Quit)) => {
                self.mode = Mode::Normal
            }
            (_, Some(Action::MoveDown)) => self.help_scroll = self.help_scroll.saturating_add(1),
            (_, Some(Action::MoveUp)) => self.help_scroll = self.help_scroll.saturating_sub(1),
            (_, Some(Action::HalfPageDown)) => self.help_scroll = self.help_scroll.saturating_add(10),
            (_, Some(Action::HalfPageUp)) => self.help_scroll = self.help_scroll.saturating_sub(10),
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::grouping::Head;
    use crate::model::parse_status;
    use crate::theme::Mode as ThemeMode;

    fn app() -> App {
        let text = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/status.json")).unwrap();
        let mut app = App::new(Config::default(), Theme::new(ThemeMode::Dark, "cyan", true, false), Keymap::default());
        app.set_status(parse_status(&text).unwrap());
        app
    }

    fn key(c: char) -> KeyEvent {
        KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    /// A blank line above each group's header but the first row's, and not above a held lane's sub-header right under
    /// ON HOLD's (in the lane view).
    #[test]
    fn a_blank_line_above_each_group() {
        let mut app = app();
        for view in ["by repository", "by lane"] {
            let gaps: Vec<usize> = (0..app.rows.len()).filter(|r| app.gap_before(*r)).collect();
            let headers: Vec<usize> = (1..app.rows.len())
                .filter(|r| match &app.rows[*r] {
                    ListRow::Header(h) => {
                        !(matches!(h.id, GroupId::HeldLane(_))
                            && matches!(&app.rows[r - 1], ListRow::Header(p) if p.id == GroupId::OnHold))
                    }
                    ListRow::Pr(_) => false,
                })
                .collect();
            assert!(!gaps.is_empty(), "{view}");
            assert_eq!(gaps, headers, "{view}");
            app.handle_key(key('v'));
        }
        app.handle_key(key('v'));
        let held =
            app.rows.iter().position(|r| matches!(r, ListRow::Header(h) if matches!(h.id, GroupId::HeldLane(_))));
        let held = held.expect("the fixture's held lane");
        assert!(matches!(&app.rows[held - 1], ListRow::Header(h) if h.id == GroupId::OnHold));
        assert!(!app.gap_before(held), "a held lane right under ON HOLD");
        // Two held lanes, the first folded: a blank line between them all the same.
        let mut two = app.rows.clone();
        let second = Head { id: GroupId::HeldLane("Other".into()), counts: Counts::default(), folded: false };
        let first = match &two[held] {
            ListRow::Header(h) => Head { folded: true, ..h.clone() },
            ListRow::Pr(_) => unreachable!(),
        };
        two.truncate(held);
        two.push(ListRow::Header(first));
        two.push(ListRow::Header(second));
        app.rows = two;
        assert!(!app.gap_before(held) && app.gap_before(held + 1), "a sibling held lane after a folded one");
    }

    /// The list scrolls by the lines it draws, the blank ones too: the selected row stays in view, and the list's end
    /// leaves no room below it.
    #[test]
    fn the_list_scrolls_by_its_lines() {
        use crate::mouse_app::ListLine::{Gap, Row};
        for height in 3..24 {
            let mut app = app();
            for _ in 0..app.rows.len() {
                app.handle_key(key('j'));
                app.scroll_list_into_view(height);
                let sel = app.selected_row().expect("a row");
                let lines = app.list_lines(height, None);
                assert!(lines.contains(&Row(sel)), "{height}: row {sel} in view: {lines:?}");
                assert!(lines.len() <= height && lines.first() != Some(&Gap), "{height}: {lines:?}");
            }
            // At the end: the last row on the last line; the list full, but for one line when the top, never blank,
            // can't be the row before a blank line (19 lines of the fixture's, as an 80×25 terminal has).
            app.handle_key(key('G'));
            app.scroll_list_into_view(height);
            let lines = app.list_lines(height, None);
            assert_eq!(lines.last(), Some(&Row(app.rows.len() - 1)), "{height}");
            assert!(lines.len() + 1 >= height, "{height}: {lines:?}");
            if lines.len() < height {
                // Short by one only when one more row above would not fit: it and its blank line take two.
                let top = app.list_offset;
                assert!(top > 0 && app.gap_before(top), "{height}: the top would be above a blank line");
            }
            if height == 19 {
                assert_eq!(lines.len(), 18, "the fixture's case of an empty last line");
            }
        }
    }

    fn code(c: KeyCode) -> KeyEvent {
        KeyEvent::new(c, KeyModifiers::NONE)
    }

    fn visible(app: &App) -> Vec<String> {
        app.rows
            .iter()
            .map(|r| match r {
                ListRow::Header(h) => {
                    let fold = if h.folded { " (folded)" } else { "" };
                    match &h.id {
                        GroupId::Repo { repo, .. } => format!("## {repo}{fold}"),
                        GroupId::Lane(name) => format!("## {name}{fold}"),
                        GroupId::NoLane => format!("## NO LANE{fold}"),
                        GroupId::OnHold => format!("## ON HOLD{fold}"),
                        GroupId::HeldLane(name) => format!("##   {name}{fold}"),
                    }
                }
                ListRow::Pr(i) => {
                    let p = app.pr(*i).unwrap();
                    format!("{} {}", p.stage().name(), p.pr_ref().short())
                }
            })
            .collect()
    }

    fn selected_short(app: &App) -> String {
        app.selected_pr().map(|p| p.pr_ref().short()).unwrap_or_default()
    }

    #[test]
    fn groups_by_repository_and_sorts_by_stage() {
        let app = app();
        assert_eq!(
            visible(&app),
            vec![
                // The repositories with a NOW, the one updated last first; then HAND, then WAIT.
                "## api",
                "NOW api#504",
                "NOW api#486",
                "NOW api#331",
                "WAIT api#512",
                "WAIT api#477",
                "## widgets",
                "NOW widgets#823",
                "HAND widgets#801",
                "WAIT widgets#790",
                // Superseded by #823: last in its repository, whatever its stage.
                "NOW widgets#813",
                "## infra",
                "NOW infra#57",
                "## legacy",
                "NOW legacy#12",
                "## cli",
                "WAIT cli#88",
                // Held by itself (#91) and through its lane (#142): last, out of their repositories.
                "## ON HOLD",
                "NOW cli#91",
                "WAIT docs#142",
            ]
        );
        // Inside a stage, the most recently updated first.
        assert_eq!(app.selected.as_deref(), Some("github.com/acme/api#504"));
        assert_eq!(app.counts, Counts { now: 7, hand: 1, wait: 4, hold: 2 });
    }

    /// An older CLI, without `next`: the stage comes from the turn (mine or to merge: NOW), the verb from its reason.
    #[test]
    fn an_older_cli_without_next_groups_by_the_turn() {
        let mut app = app();
        let mut status = app.status.clone().unwrap();
        for pr in &mut status.prs {
            pr.next = None;
            pr.hold = None;
        }
        app.set_status(status);
        let api: Vec<String> = visible(&app).into_iter().take(6).collect();
        assert_eq!(api, ["## api", "NOW api#504", "NOW api#486", "NOW api#331", "WAIT api#512", "WAIT api#477"]);
        assert_eq!(app.selected_pr().unwrap().verb(), "review requested");
        assert_eq!(app.counts.hold, 0);
    }

    #[test]
    fn fuzzy_filter_over_repo_number_title_author_label_stage_next_and_lane() {
        let mut app = app();
        let mut only = |q: &str| {
            app.filter = q.into();
            app.rebuild();
            visible(&app).into_iter().filter(|r| !r.starts_with("##")).collect::<Vec<_>>()
        };
        assert_eq!(only("813"), vec!["NOW widgets#813"]);
        // The author, and the verbs that name kofi-r.
        assert_eq!(only("kofi"), vec!["HAND widgets#801", "WAIT widgets#790", "WAIT docs#142"]);
        // fzf syntax: a leading ' asks for an exact substring.
        assert_eq!(only("'loop"), vec!["NOW api#504"]);
        assert_eq!(only("nit loop"), vec!["NOW api#504"]);
        assert_eq!(only("churning"), vec!["WAIT widgets#790", "NOW widgets#813"]);
        assert_eq!(only("wdgt strm"), vec!["NOW widgets#823", "NOW widgets#813"]);
        assert_eq!(only("acme/api pagin"), vec!["WAIT api#512"]);
        assert!(only("zzzz-nothing").is_empty());
        assert_eq!(only("acme/api !nit"), vec!["NOW api#486", "NOW api#331", "WAIT api#512", "WAIT api#477"]);
        // The stage, the next action, the lane (#486's is Audit log).
        assert_eq!(only("'hand"), vec!["HAND widgets#801"]);
        assert_eq!(only("'again"), vec!["NOW api#331", "HAND widgets#801"]);
        assert_eq!(only("'audit"), vec!["NOW api#486", "WAIT api#512"]);
    }

    #[test]
    fn filter_mode_keeps_or_clears_the_query() {
        let mut app = app();
        app.handle_key(key('/'));
        assert_eq!(app.mode, Mode::Filter);
        for c in "'dry".chars() {
            app.handle_key(key(c));
        }
        assert_eq!(app.filter, "'dry");
        assert_eq!(app.selected.as_deref(), Some("github.com/acme/cli#88"));
        assert_eq!(app.counts, Counts { now: 0, hand: 0, wait: 1, hold: 0 });
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, Mode::Normal);
        assert_eq!(app.filter, "'dry");
        app.handle_key(code(KeyCode::Esc));
        assert!(app.filter.is_empty());
        assert_eq!(app.rows.len(), 20);
    }

    #[test]
    fn navigation_moves_over_prs_and_groups() {
        let mut app = app();
        app.handle_key(key('j'));
        assert_eq!(selected_short(&app), "api#486");
        app.handle_key(key(']'));
        assert_eq!(selected_short(&app), "widgets#823");
        app.handle_key(key(']'));
        assert_eq!(selected_short(&app), "infra#57");
        app.handle_key(key('['));
        assert_eq!(selected_short(&app), "widgets#823");
        app.handle_key(key('G'));
        assert_eq!(selected_short(&app), "docs#142");
        app.handle_key(key('['));
        assert_eq!(selected_short(&app), "cli#88");
        app.handle_key(key('g'));
        app.handle_key(key('g'));
        assert_eq!(selected_short(&app), "api#504");
        app.handle_key(key('k'));
        assert_eq!(selected_short(&app), "api#504");
    }

    /// `z` folds the group under the cursor, which rests on its header (its PRs are not selectable), and unfolds it
    /// there; `[`/`]` stop on a folded header; the folds stay over a refresh and a filter.
    #[test]
    fn folding_a_group() {
        let mut app = app();
        let api = GroupId::Repo { host: "github.com".into(), owner: "acme".into(), repo: "api".into() };
        app.handle_key(key('j'));
        app.handle_key(key('z'));
        assert_eq!(&visible(&app)[..3], ["## api (folded)", "## widgets", "NOW widgets#823"]);
        assert_eq!((app.selected.as_deref(), app.selected_group.as_ref()), (None, Some(&api)));
        assert_eq!(app.selected_row(), Some(0));
        // The header still counts the group's PRs, and the header line every PR listed.
        assert!(matches!(&app.rows[0], ListRow::Header(h) if h.counts == Counts { now: 3, hand: 0, wait: 2, hold: 0 }));
        assert_eq!(app.counts.now, 7);
        app.handle_key(key('j'));
        assert_eq!(selected_short(&app), "widgets#823");
        app.handle_key(key('k'));
        assert_eq!(app.selected_group.as_ref(), Some(&api));
        app.handle_key(key(']'));
        app.handle_key(key('['));
        assert_eq!((app.selected.as_deref(), app.selected_group.as_ref()), (None, Some(&api)));
        // A PR's action on a folded header does nothing but say so.
        app.handle_key(key('H'));
        assert_eq!(app.mode, Mode::Normal);
        // Remembered: over a refresh and a filter.
        refreshed(&mut app);
        app.filter = "acme".into();
        app.rebuild();
        app.filter.clear();
        app.rebuild();
        assert_eq!(visible(&app)[0], "## api (folded)");
        // Unfolded: the cursor on its first PR.
        app.handle_key(key('z'));
        assert_eq!(visible(&app)[..2], ["## api", "NOW api#504"]);
        assert_eq!((selected_short(&app).as_str(), app.selected_group.as_ref()), ("api#504", None));
        // ON HOLD folds as the others do; G then rests on its header.
        app.handle_key(key('G'));
        app.handle_key(key('z'));
        app.handle_key(key('G'));
        assert_eq!(app.selected_group, Some(GroupId::OnHold));
        assert_eq!(visible(&app).last().map(String::as_str), Some("## ON HOLD (folded)"));
    }

    /// `v`: the lanes in the config's order (Proxy, empty, too), NO LANE, then ON HOLD: the held lane Docs first, its
    /// PR under it, then the PR held on its own. The selected PR stays selected; `v` again, the repository view.
    #[test]
    fn the_lane_view() {
        let mut app = app();
        app.handle_key(key('j'));
        app.handle_key(key('v'));
        assert_eq!(app.grouping, Grouping::Lane);
        assert_eq!(
            visible(&app),
            vec![
                "## Widget export",
                "NOW widgets#823",
                "NOW widgets#813",
                "## Audit log",
                "NOW api#486",
                "WAIT api#512",
                "## Proxy",
                "## NO LANE",
                "NOW api#504",
                "NOW api#331",
                "NOW infra#57",
                "NOW legacy#12",
                "HAND widgets#801",
                "WAIT widgets#790",
                "WAIT api#477",
                "WAIT cli#88",
                "## ON HOLD",
                "##   Docs",
                "WAIT docs#142",
                "NOW cli#91",
            ]
        );
        assert_eq!(selected_short(&app), "api#486");
        assert_eq!(app.counts, Counts { now: 7, hand: 1, wait: 4, hold: 2 });
        app.handle_key(key('v'));
        assert_eq!(app.grouping, Grouping::Repository);
        assert_eq!(selected_short(&app), "api#486");
        assert_eq!(visible(&app)[0], "## api");
    }

    /// In the lane view the cursor stops on a lane's header (Proxy's, empty, too), not on NO LANE's or ON HOLD's
    /// unless folded; `[` and `]` go from group to group, the PRs held on their own being one after the held lanes'.
    #[test]
    fn navigation_in_the_lane_view() {
        let mut app = app();
        app.handle_key(key('v'));
        app.handle_key(key('g'));
        app.handle_key(key('g'));
        let at = |app: &App| match app.selected_header() {
            Some(h) => format!("{:?}", h.id),
            None => selected_short(app),
        };
        assert_eq!(at(&app), r#"Lane("Widget export")"#, "the first row: a lane's header");
        let mut seen = vec![at(&app)];
        for _ in 0..8 {
            app.handle_key(key('j'));
            seen.push(at(&app));
        }
        assert_eq!(
            seen,
            [
                r#"Lane("Widget export")"#,
                "widgets#823",
                "widgets#813",
                r#"Lane("Audit log")"#,
                "api#486",
                "api#512",
                r#"Lane("Proxy")"#,
                "api#504",
                "api#331",
            ]
        );
        app.handle_key(key('G'));
        assert_eq!(at(&app), "cli#91");
        app.handle_key(key('k'));
        app.handle_key(key('k'));
        assert_eq!(at(&app), r#"HeldLane("Docs")"#);
        // From the PRs held on their own: [ to the held lane, then NO LANE (ON HOLD's first row is the held lane's).
        app.handle_key(key('G'));
        app.handle_key(key('['));
        assert_eq!(at(&app), r#"HeldLane("Docs")"#);
        app.handle_key(key('['));
        assert_eq!(at(&app), "api#504");
        app.handle_key(key('['));
        assert_eq!(at(&app), r#"Lane("Proxy")"#);
        app.handle_key(key(']'));
        assert_eq!(at(&app), "api#504");
        app.handle_key(key(']'));
        assert_eq!(at(&app), r#"HeldLane("Docs")"#);
        app.handle_key(key(']'));
        assert_eq!(at(&app), "cli#91");
        app.handle_key(key(']'));
        assert_eq!(at(&app), "cli#91", "the last group");
    }

    /// `z` in the lane view: on a lane's header or one of its PRs, the lane folds, the cursor on its header; unfolded,
    /// it stays there. On a PR held on its own, ON HOLD folds (the held lanes with it); on a held lane's PR, the held
    /// lane. A folded lane's header still counts its PRs.
    #[test]
    fn folding_in_the_lane_view() {
        let mut app = app();
        for c in "vggjz".chars() {
            app.handle_key(key(c));
        }
        assert_eq!(&visible(&app)[..2], ["## Widget export (folded)", "## Audit log"]);
        assert_eq!(app.selected_group, Some(GroupId::Lane("Widget export".into())));
        assert!(matches!(&app.rows[0], ListRow::Header(h) if h.counts.now == 2));
        app.handle_key(key('z'));
        assert_eq!(&visible(&app)[..2], ["## Widget export", "NOW widgets#823"]);
        assert_eq!(app.selected_group, Some(GroupId::Lane("Widget export".into())));
        // A held lane's PR folds the held lane.
        app.handle_key(key('G'));
        app.handle_key(key('k'));
        assert_eq!(selected_short(&app), "docs#142");
        app.handle_key(key('z'));
        assert_eq!(visible(&app)[visible(&app).len() - 3..], ["## ON HOLD", "##   Docs (folded)", "NOW cli#91"]);
        // A PR held on its own folds ON HOLD, the held lanes with it.
        app.handle_key(key('G'));
        app.handle_key(key('z'));
        assert_eq!(visible(&app).last().map(String::as_str), Some("## ON HOLD (folded)"));
        assert_eq!(app.selected_group, Some(GroupId::OnHold));
        // The folds are the view's: the repository view's ON HOLD is folded too (the same group), its repositories not.
        app.handle_key(key('v'));
        assert_eq!(visible(&app)[0], "## api");
        assert_eq!(visible(&app).last().map(String::as_str), Some("## ON HOLD (folded)"));
    }

    /// The filter in the lane view: the lane's name matches its PRs; the lanes the filter leaves empty go.
    #[test]
    fn the_filter_in_the_lane_view() {
        let mut app = app();
        app.handle_key(key('v'));
        app.filter = "'audit".into();
        app.rebuild();
        assert_eq!(visible(&app), ["## Audit log", "NOW api#486", "WAIT api#512"]);
        app.filter = "'freeze".into();
        app.rebuild();
        assert!(visible(&app).is_empty(), "a hold's note is not matched");
        app.filter = "'docs#".into();
        app.rebuild();
        assert_eq!(visible(&app), ["## ON HOLD", "##   Docs", "WAIT docs#142"]);
    }

    /// A filter that leaves out the selected PR puts the cursor on the first row, not on a folded group the PR is not in:
    /// ON HOLD folded, api#504 (not held) filtered out, the cursor goes to cli#88. A held PR filtered out does not
    /// land on ON HOLD either; one listed, in a folded group, rests on its header.
    #[test]
    fn a_filtered_out_pr_does_not_select_a_folded_group() {
        let mut app = app();
        for c in "Gzgg".chars() {
            app.handle_key(key(c));
        }
        assert_eq!(selected_short(&app), "api#504");
        app.filter = "'cli".into();
        app.rebuild();
        assert_eq!((selected_short(&app).as_str(), app.selected_group.as_ref()), ("cli#88", None));
        // Held, listed, in the folded ON HOLD: its header.
        app.filter.clear();
        app.rebuild();
        app.selected = Some("github.com/acme/cli#91".into());
        app.selected_group = None;
        app.rebuild();
        assert_eq!(app.selected_group, Some(GroupId::OnHold));
        // Lane view: a held lane's PR in a folded ON HOLD rests on ON HOLD's header.
        app.selected = Some("github.com/acme/docs#142".into());
        app.selected_group = None;
        app.grouping = Grouping::Lane;
        app.rebuild();
        assert_eq!(app.selected_group, Some(GroupId::OnHold));
    }

    /// `i` shows the label, sparkline, rounds and flags on each row; hidden at start.
    #[test]
    fn info_is_a_toggle() {
        let mut app = app();
        assert!(!app.show_info);
        app.handle_key(key('i'));
        assert!(app.show_info);
        app.handle_key(key('i'));
        assert!(!app.show_info);
    }

    #[test]
    fn enter_opens_full_screen_detail_only_when_narrow() {
        let mut app = app();
        app.size = (80, 24);
        app.handle_key(code(KeyCode::Enter));
        assert!(app.fullscreen);
        assert_eq!(app.focus, Focus::Detail);
        app.handle_key(code(KeyCode::Esc));
        assert!(!app.fullscreen);
        assert_eq!(app.focus, Focus::List);

        app.size = (160, 45);
        app.handle_key(code(KeyCode::Enter));
        assert!(!app.fullscreen);
        assert_eq!(app.focus, Focus::Detail);
        app.handle_key(code(KeyCode::Tab));
        assert_eq!(app.focus, Focus::List);
    }

    #[test]
    fn list_arrows_switch_tabs_without_focusing_visible_detail_or_fetching_again() {
        for width in [160, 120] {
            let mut app = app();
            app.size = (width, 45);
            app.handle_key(code(KeyCode::Down));
            let selected = app.selected.clone().unwrap();
            let settled = app.selected_at.unwrap() + Duration::from_millis(150);

            app.handle_key(code(KeyCode::Right));
            assert_eq!(app.tab, Tab::Rounds);
            assert_eq!(app.focus, Focus::List);
            assert_eq!(app.selected.as_deref(), Some(selected.as_str()));
            assert!(app.effects.is_empty(), "switching tabs doesn't start a show");

            app.tick(settled - Duration::from_millis(1));
            assert!(app.effects.is_empty(), "switching tabs doesn't bypass the settle delay");
            app.tick(settled);
            let req = last_request(&app);
            assert_eq!(req.key, selected);
            app.effects.clear();
            app.on_worker(WorkerMsg::Show { id: req.id, key: req.key, result: Ok(show_of(&selected, "preview")) });
            app.handle_key(code(KeyCode::Left));
            assert_eq!(app.tab, Tab::Overview);
            app.tick(settled);
            assert!(app.effects.is_empty(), "switching tabs reuses the preview");

            app.handle_key(code(KeyCode::Down));
            assert_eq!(selected_short(&app), "api#331");
        }
    }

    #[test]
    fn list_arrows_open_detail_on_narrow_screens_only_for_a_pr() {
        let mut app = app();
        app.size = (80, 24);
        app.handle_key(key('z'));
        assert!(app.selected_header().is_some());
        app.handle_key(code(KeyCode::Right));
        assert_eq!(app.tab, Tab::Overview);
        assert!(!app.fullscreen);

        app.handle_key(key('z'));
        assert!(app.selected_pr().is_some());
        let settled = app.selected_at.unwrap() + Duration::from_millis(150);
        app.tick(settled);
        assert!(app.effects.is_empty(), "a narrow list alone doesn't fetch detail");
        app.handle_key(code(KeyCode::Left));
        assert_eq!(app.tab, Tab::Shepherd);
        assert!(app.fullscreen);
        assert_eq!(app.focus, Focus::Detail);
        app.tick(settled);
        assert!(matches!(&app.effects[..], [Effect::LoadShow(req)] if Some(&req.key) == app.selected.as_ref()));
        app.handle_key(code(KeyCode::Esc));
        assert!(!app.fullscreen);
        assert_eq!(app.focus, Focus::List);
    }

    #[test]
    fn rounds_tab_opens_a_round() {
        let mut app = app();
        // widgets#813, 14 rounds: the last of the second group.
        for c in "]jjj2".chars() {
            app.handle_key(key(c));
        }
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.focus, Focus::Detail);
        app.handle_key(key('j'));
        app.handle_key(key('j'));
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.detail.round_view, Some(3));
        app.handle_key(code(KeyCode::Esc));
        assert_eq!(app.detail.round_view, None);
        app.handle_key(key('G'));
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.detail.round_view, Some(14));
    }

    #[test]
    fn palette_runs_actions_by_name() {
        let mut app = app();
        app.handle_key(key(':'));
        for c in "help".chars() {
            app.handle_key(key(c));
        }
        assert_eq!(app.palette_items()[0], Action::Help);
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, Mode::Help);
        app.handle_key(code(KeyCode::Esc));
        assert_eq!(app.mode, Mode::Normal);
        // :inbox and :unmute too, and the drafts' actions.
        app.palette_query = "inbox".into();
        assert_eq!(app.palette_items()[0], Action::Inbox);
        app.palette_query = "reject".into();
        assert_eq!(app.palette_items()[0], Action::RejectDraft);
        app.palette_query = "unmute".into();
        assert_eq!(app.palette_items()[0], Action::Unmute);
        // :mute-stale by its name, with a dash or an underscore, or by its title.
        for q in ["mute-stale", "mute_stale", "stale"] {
            app.palette_query = q.into();
            assert_eq!(app.palette_items()[0], Action::MuteStale, "{q}");
        }
    }

    #[test]
    fn refresh_and_worker_messages() {
        let mut app = app();
        app.handle_key(key('R'));
        assert!(app.refreshing);
        assert_eq!(app.effects, vec![Effect::Inbox(1), Effect::Refresh]);
        app.handle_key(key('R'));
        assert_eq!(app.effects.len(), 2);
        app.on_worker(WorkerMsg::Status { cached: false, result: Err("boom".into()) });
        assert!(!app.refreshing);
        assert_eq!(app.status_error.as_deref(), Some("boom"));
        assert!(app.status.is_some(), "old data stays on screen");
    }

    /// A loaded detail without rounds is the truth: the Rounds tab offers none, whatever the cached list summarised.
    #[test]
    fn an_empty_detail_has_no_rounds() {
        let mut app = app();
        // api#504 has rounds in the list.
        let key = app.selected.clone().unwrap();
        assert!(!app.round_numbers().is_empty());
        let show = crate::model::parse_show(&format!(r#"{{"schema":1,"key":"{key}","rounds":[]}}"#)).unwrap();
        app.set_show(&key, Ok(show));
        assert_eq!(app.round_numbers(), Vec::<u32>::new());
        // Until a detail loads, the list's summaries stand: a PR whose detail failed, with nothing read before.
        let mut app = self::app();
        app.set_show(&key, Err("down".into()));
        assert!(!app.round_numbers().is_empty());
    }

    fn show_of(key: &str, description: &str) -> Show {
        let text = format!(r#"{{"schema":1,"key":"{key}","description":"{description}","rounds":[]}}"#);
        crate::model::parse_show(&text).unwrap()
    }

    /// The `show` request the app asked for last.
    fn last_request(app: &App) -> ShowRequest {
        match app.effects.iter().rev().find(|e| matches!(e, Effect::LoadShow(_))) {
            Some(Effect::LoadShow(req)) => req.clone(),
            _ => panic!("no show request in {:?}", app.effects),
        }
    }

    fn description(app: &App) -> Option<String> {
        match app.selected_show()? {
            ShowState::Loaded(s, _) => s.description.clone(),
            _ => None,
        }
    }

    /// The PR's turn: a review asked of me at `since`.
    fn asked(status: &mut Status, key: &str, since: &str) {
        let pr = status.prs.iter_mut().find(|p| p.key == key).unwrap();
        let text = "Review".into();
        let stage = crate::model::Stage::Now;
        pr.next = Some(crate::model::Next { stage, action: Some("review".into()), text, since: Some(since.into()) });
    }

    fn refreshed(app: &mut App) {
        let status = app.status.clone().unwrap();
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
    }

    #[test]
    fn opening_a_turn_waits_for_a_successful_current_detail() {
        let mut app = app();
        let pr_key = app.selected.clone().unwrap();
        let mut status = app.status.clone().unwrap();
        asked(&mut status, &pr_key, "2026-11-26T08:00:00Z");
        app.turn_reads = TurnReads::new(Some(Default::default()));
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status.clone()) });
        let unread = |app: &App| app.turn_reads.unread(app.status.as_ref().unwrap().find(&pr_key).unwrap());

        app.set_show(&pr_key, Ok(show_of(&pr_key, "background peek")));
        app.handle_key(key('j'));
        app.handle_key(key('k'));
        app.handle_key(code(KeyCode::Right));
        assert!(unread(&app));

        refreshed(&mut app);
        app.handle_key(code(KeyCode::Enter));
        assert!(unread(&app)); // The preview now on screen is stale.
        app.set_show(&pr_key, Err("unavailable".into()));
        assert!(unread(&app));
        app.set_show(&pr_key, Ok(show_of(&pr_key, "now visible")));
        assert!(!unread(&app));

        asked(&mut status, &pr_key, "2026-11-27T08:00:00Z");
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        assert!(unread(&app));
        app.set_show(&pr_key, Ok(show_of(&pr_key, "unsolicited refresh while detail has focus")));
        assert!(unread(&app));
        app.handle_key(key('1'));
        assert!(!unread(&app));
    }

    #[test]
    fn opening_a_cached_turn_does_not_acknowledge_the_newer_turn() {
        let mut app = app();
        let pr_key = app.selected.clone().unwrap();
        let mut status = app.status.clone().unwrap();
        asked(&mut status, &pr_key, "2026-11-26T08:00:00Z");
        app.turn_reads = TurnReads::new(Some(Default::default()));
        app.set_status(status.clone());
        app.set_show(&pr_key, Ok(show_of(&pr_key, "cached")));
        app.handle_key(code(KeyCode::Enter));
        assert!(app.turn_reads.take_changes().is_none());
        asked(&mut status, &pr_key, "2026-11-27T08:00:00Z");
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        app.set_show(&pr_key, Ok(show_of(&pr_key, "fresh")));
        assert!(app.turn_reads.unread(app.selected_pr().unwrap()));
    }

    /// A `show` answer counts only when it answers the PR's current request: one of an earlier request (a late or
    /// repeated message) is dropped, whether it comes after the current answer or before it.
    #[test]
    fn an_answer_to_an_earlier_request_is_dropped() {
        for late_first in [false, true] {
            let mut app = app();
            let key = app.selected.clone().unwrap();
            app.request_show(Instant::now(), Duration::ZERO);
            let first = last_request(&app);
            app.on_worker(WorkerMsg::Show { id: first.id, key: key.clone(), result: Ok(show_of(&key, "first")) });
            assert_eq!(description(&app).as_deref(), Some("first"));
            refreshed(&mut app);
            app.request_show(Instant::now(), Duration::ZERO);
            let second = last_request(&app);
            assert_ne!(first.id, second.id);
            let late =
                |app: &mut App, result| app.on_worker(WorkerMsg::Show { id: first.id, key: key.clone(), result });
            if late_first {
                late(&mut app, Ok(show_of(&key, "late")));
                late(&mut app, Err("late failure".into()));
                assert_ne!(description(&app).as_deref(), Some("late"), "late first");
            }
            app.on_worker(WorkerMsg::Show { id: second.id, key: key.clone(), result: Ok(show_of(&key, "second")) });
            assert_eq!(description(&app).as_deref(), Some("second"));
            late(&mut app, Ok(show_of(&key, "late")));
            late(&mut app, Err("late failure".into()));
            assert_eq!(description(&app).as_deref(), Some("second"), "late first: {late_first}");
            app.effects.clear();
            app.request_show(Instant::now(), Duration::ZERO);
            assert!(app.effects.is_empty(), "the fresh detail is there: nothing more to ask");
        }
    }

    /// A status refresh keeps the detail read for the PR and its account while it is read again: a success replaces it,
    /// a failure keeps it, stale, with the error. The detail of another account is not shown for the PR.
    #[test]
    fn a_refresh_keeps_the_detail_until_its_replacement() {
        let mut app = app();
        let key = app.selected.clone().unwrap();
        let state = |app: &App| match app.selected_show() {
            Some(ShowState::Loaded(s, f)) => format!("{} {f:?}", s.description.clone().unwrap_or_default()),
            other => format!("{other:?}"),
        };
        let answer = |app: &mut App, result| {
            app.request_show(Instant::now(), Duration::ZERO);
            let req = last_request(app);
            app.on_worker(WorkerMsg::Show { id: req.id, key: req.key, result });
        };
        answer(&mut app, Ok(show_of(&key, "first")));
        assert_eq!(state(&app), "first Fresh");
        refreshed(&mut app);
        assert_eq!(state(&app), "first Updating");
        answer(&mut app, Err("down".into()));
        assert_eq!(state(&app), r#"first Stale("down")"#);
        refreshed(&mut app);
        answer(&mut app, Ok(show_of(&key, "second")));
        assert_eq!(state(&app), "second Fresh");
        // The PR is listed by another account now: that one's detail is asked for, the other's is not shown.
        let mut status = app.status.clone().unwrap();
        status.prs.iter_mut().find(|p| p.key == key).unwrap().account = Some("other".into());
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        assert_eq!(state(&app), "Some(Loading)");
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(last_request(&app).account.as_deref(), Some("other"));
    }

    /// Moves the selection to the PR `key`, settled.
    fn select(app: &mut App, key: &str) {
        app.selected = Some(key.to_string());
        app.selected_at = None;
    }

    /// The `show` requests asked for since the effects were last cleared, by key.
    fn requests(app: &App) -> Vec<ShowRequest> {
        app.effects
            .iter()
            .filter_map(|e| match e {
                Effect::LoadShow(req) => Some(req.clone()),
                _ => None,
            })
            .collect()
    }

    /// The list on screen with a round posted on the PR `key` since: its number.
    fn with_a_new_round(app: &App, key: &str) -> (Status, u32) {
        let mut status = app.status.clone().unwrap();
        let pr = status.prs.iter_mut().find(|p| p.key == key).unwrap();
        let round = pr.rounds.last().map_or(1, |r| r.round + 1);
        pr.rounds.push(crate::model::RoundSummary {
            round,
            at: Some("2026-12-14T19:00:15Z".into()),
            ..Default::default()
        });
        (status, round)
    }

    /// The PR's detail with these rounds.
    fn show_with_rounds(key: &str, rounds: &[u32]) -> Show {
        let rounds = rounds.iter().map(|&round| crate::model::RoundRecord { round, ..Default::default() }).collect();
        Show { key: key.to_string(), rounds, ..Show::default() }
    }

    /// The list after a refresh that finds a new round on a PR other than the selected one: the app and that PR's key.
    fn refreshed_with_a_new_round() -> (App, String) {
        let mut app = app();
        let selected = app.selected.clone().unwrap();
        let other = app.status.as_ref().unwrap().prs.iter().find(|p| p.key != selected).unwrap().key.clone();
        let (status, _) = with_a_new_round(&app, &other);
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        app.effects.clear();
        (app, other)
    }

    /// A refresh that finds a new round on a PR (a job's, or anyone's) reads that PR's detail in the background, beside
    /// the selected PR's: once selected, it is current, with no wait and no `⟳ updating`. A PR whose rounds did not
    /// change is read when it is shown.
    #[test]
    fn a_new_round_reads_the_detail_in_the_background() {
        let mut app = app();
        let selected = app.selected.clone().unwrap();
        let other = app.status.as_ref().unwrap().prs.iter().find(|p| p.key != selected).unwrap().key.clone();
        let (status, round) = with_a_new_round(&app, &other);
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        let asked = requests(&app);
        assert_eq!(asked.iter().map(|r| r.key.as_str()).collect::<Vec<_>>(), [selected.as_str(), other.as_str()]);
        for req in asked {
            let show = if req.key == other { show_with_rounds(&other, &[round]) } else { show_of(&req.key, "sel") };
            app.on_worker(WorkerMsg::Show { id: req.id, key: req.key.clone(), result: Ok(show) });
        }
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert!(app.effects.is_empty(), "no other PR changed: nothing more to read");

        // Selected, its Rounds tab has the new round at once, current: no `⟳ updating`, no read.
        select(&mut app, &other);
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh))));
        assert_eq!(app.round_numbers(), [round]);
        app.request_show(Instant::now(), Duration::ZERO);
        assert!(app.effects.is_empty());

        // The same rounds in the next refresh: the selected PR is read again, nothing in the background.
        refreshed(&mut app);
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(requests(&app).iter().map(|r| r.key.clone()).collect::<Vec<_>>(), [other]);
    }

    /// A background read never holds up the PR the selection rests on: it has a slot of its own.
    #[test]
    fn a_background_read_does_not_delay_the_visible_detail() {
        let (mut app, other) = refreshed_with_a_new_round();
        let selected = app.selected.clone().unwrap();
        app.request_show(Instant::now(), Duration::ZERO);
        for r in requests(&app).into_iter().filter(|r| r.key == selected) {
            app.on_worker(WorkerMsg::Show { id: r.id, key: r.key, result: Ok(show_of(&selected, "sel")) });
        }
        assert!(requests(&app).iter().any(|r| r.key == other), "the background read runs");
        let status = app.status.clone().unwrap();
        let third = status.prs.iter().find(|p| p.key != selected && p.key != other).unwrap().key.clone();
        select(&mut app, &third);
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(last_request(&app).key, third, "the visible detail does not wait for the background one");
    }

    /// Background reads run in any view: a job's PR is read while its log is open, and is current back on the
    /// dashboard. The visible detail is still not read outside it.
    #[test]
    fn a_background_read_runs_while_the_jobs_view_is_open() {
        let (mut app, other) = refreshed_with_a_new_round();
        app.view = View::Jobs;
        app.request_show(Instant::now(), Duration::ZERO);
        let asked = requests(&app);
        assert_eq!(asked.iter().map(|r| r.key.as_str()).collect::<Vec<_>>(), [other.as_str()]);
        app.on_worker(WorkerMsg::Show { id: asked[0].id, key: other.clone(), result: Ok(show_of(&other, "bg")) });
        app.view = View::Dashboard;
        select(&mut app, &other);
        assert_eq!(description(&app).as_deref(), Some("bg"));
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh))));
    }

    /// Selecting the PR whose detail is being read in the background starts no second read: that answer serves.
    #[test]
    fn selecting_a_pr_read_in_the_background_waits_for_that_read() {
        let (mut app, other) = refreshed_with_a_new_round();
        app.view = View::Jobs;
        app.request_show(Instant::now(), Duration::ZERO);
        let bg = last_request(&app);
        app.view = View::Dashboard;
        select(&mut app, &other);
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert!(app.effects.is_empty(), "read twice: {:?}", app.effects);
        app.on_worker(WorkerMsg::Show { id: bg.id, key: other.clone(), result: Ok(show_of(&other, "bg")) });
        assert_eq!(description(&app).as_deref(), Some("bg"));
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh))));
    }

    /// A background read that answers after a newer read of the same PR (a refresh came between, and the PR was then
    /// selected) is from an older list: in either order, the newer read is the one on screen.
    #[test]
    fn a_late_background_answer_does_not_replace_a_newer_read() {
        for background_last in [true, false] {
            let (mut app, other) = refreshed_with_a_new_round();
            app.view = View::Jobs;
            app.request_show(Instant::now(), Duration::ZERO);
            let bg = last_request(&app);
            refreshed(&mut app);
            app.view = View::Dashboard;
            select(&mut app, &other);
            app.effects.clear();
            app.request_show(Instant::now(), Duration::ZERO);
            let visible = last_request(&app);
            assert_eq!(visible.key, other, "the background read is for an older list: the PR is read again");
            let late = WorkerMsg::Show { id: bg.id, key: other.clone(), result: Ok(show_of(&other, "older")) };
            let newer = WorkerMsg::Show { id: visible.id, key: other.clone(), result: Ok(show_of(&other, "newer")) };
            if background_last {
                app.on_worker(newer);
                app.on_worker(late);
            } else {
                app.on_worker(late);
                app.on_worker(newer);
            }
            assert_eq!(description(&app).as_deref(), Some("newer"), "background last: {background_last}");
            assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Fresh))));
            app.effects.clear();
            app.request_show(Instant::now(), Duration::ZERO);
            assert!(app.effects.is_empty(), "nothing to read again: {:?}", app.effects);
        }
    }

    /// A newer read that fails, and an older one that succeeds, on a PR never read before: in either order, the older
    /// detail is on screen, marked stale with the newer failure, not lost.
    #[test]
    fn an_older_success_fills_in_for_a_newer_failure() {
        for failure_first in [true, false] {
            let (mut app, other) = refreshed_with_a_new_round();
            app.view = View::Jobs;
            app.request_show(Instant::now(), Duration::ZERO);
            let bg = last_request(&app);
            refreshed(&mut app);
            app.view = View::Dashboard;
            select(&mut app, &other);
            app.effects.clear();
            app.request_show(Instant::now(), Duration::ZERO);
            let visible = last_request(&app);
            let older = WorkerMsg::Show { id: bg.id, key: other.clone(), result: Ok(show_of(&other, "older")) };
            let newer = WorkerMsg::Show { id: visible.id, key: other.clone(), result: Err("down".into()) };
            if failure_first {
                app.on_worker(newer);
                app.on_worker(older);
            } else {
                app.on_worker(older);
                app.on_worker(newer);
            }
            assert_eq!(description(&app).as_deref(), Some("older"), "failure first: {failure_first}");
            assert!(
                matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Stale(e))) if e == "down"),
                "failure first: {failure_first}: {:?}",
                app.selected_show()
            );
        }
    }

    /// A visible read asked before a refresh does not stand for a PR that refresh found a new round on, once the
    /// selection has moved away from it: the PR is read again in the background.
    #[test]
    fn an_older_visible_read_does_not_take_the_place_of_a_background_one() {
        let mut app = app();
        let selected = app.selected.clone().unwrap();
        let other = app.status.as_ref().unwrap().prs.iter().find(|p| p.key != selected).unwrap().key.clone();
        select(&mut app, &other);
        app.request_show(Instant::now(), Duration::ZERO);
        let older = last_request(&app);
        assert_eq!(older.key, other);
        select(&mut app, &selected);
        let (status, _) = with_a_new_round(&app, &other);
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        let asked = requests(&app);
        assert!(asked.iter().any(|r| r.key == other && r.id != older.id), "not read again: {asked:?}");
    }

    /// A round can change the account that lists a PR (a PR of one account that another reviews): it is read in the
    /// background as the account that lists it now, and the old account's answer is not current.
    #[test]
    fn a_new_round_under_another_account_is_read_as_that_account() {
        let mut app = app();
        let selected = app.selected.clone().unwrap();
        let other = app.status.as_ref().unwrap().prs.iter().find(|p| p.key != selected).unwrap().key.clone();
        app.set_show(&other, Ok(show_of(&other, "as the old account")));
        let (mut status, _) = with_a_new_round(&app, &other);
        let pr = status.prs.iter_mut().find(|p| p.key == other).unwrap();
        pr.account = Some("alt".into());
        app.view = View::Jobs;
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        let req = last_request(&app);
        assert_eq!((req.key.as_str(), req.account.as_deref()), (other.as_str(), Some("alt")));
    }

    /// A round posted while its PR is read in the background: that answer is from before the round, and is not taken.
    #[test]
    fn a_round_posted_during_a_background_read_does_not_take_its_answer() {
        let (mut app, other) = refreshed_with_a_new_round();
        app.view = View::Jobs;
        app.request_show(Instant::now(), Duration::ZERO);
        let bg = last_request(&app);
        app.invalidate_show(&other);
        app.on_worker(WorkerMsg::Show { id: bg.id, key: other.clone(), result: Ok(show_of(&other, "pre-post")) });
        app.view = View::Dashboard;
        select(&mut app, &other);
        assert_ne!(description(&app).as_deref(), Some("pre-post"));
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(last_request(&app).key, other, "read again once shown");
    }

    #[test]
    fn a_round_posted_during_a_read_does_not_take_its_answer() {
        let mut app = app();
        let key = app.selected.clone().unwrap();
        app.set_show(&key, Ok(show_of(&key, "last good")));
        refreshed(&mut app);
        app.request_show(Instant::now(), Duration::ZERO);
        let before = last_request(&app);

        app.invalidate_show(&key);
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        assert!(app.effects.is_empty(), "only one show may be in flight");
        app.on_worker(WorkerMsg::Show { id: before.id, key: key.clone(), result: Ok(show_of(&key, "pre-post")) });
        assert_eq!(description(&app).as_deref(), Some("last good"));
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Updating))));

        app.request_show(Instant::now(), Duration::ZERO);
        let after = last_request(&app);
        assert_ne!(after.id, before.id);
        app.on_worker(WorkerMsg::Show { id: after.id, key, result: Err("down".into()) });
        assert_eq!(description(&app).as_deref(), Some("last good"));
        assert!(matches!(app.selected_show(), Some(ShowState::Loaded(_, Freshness::Stale(e))) if e == "down"));
    }

    #[test]
    fn a_posted_round_waits_to_reload_until_the_detail_is_visible() {
        let mut app = app();
        let key = app.selected.clone().unwrap();
        app.set_show(&key, Ok(show_of(&key, "last good")));
        app.invalidate_show(&key);
        for view in [View::Jobs, View::Log, View::Inbox] {
            app.view = view;
            app.tick(Instant::now() + Duration::from_secs(1));
            assert!(app.effects.is_empty(), "started a detail read in {view:?}");
        }
        app.view = View::Dashboard;
        app.tick(Instant::now() + Duration::from_secs(1));
        assert_eq!(last_request(&app).key, key);
    }

    /// One `show` at a time: browsing the list while it runs asks for nothing more, and once it answers, the PR selected
    /// then is the one asked for next, not each one passed over.
    #[test]
    fn one_show_at_a_time_and_the_latest_selection_next() {
        let mut app = app();
        let shows = |app: &App| app.effects.iter().filter(|e| matches!(e, Effect::LoadShow(_))).count();
        app.request_show(Instant::now(), Duration::ZERO);
        let first = last_request(&app);
        for _ in 0..3 {
            app.handle_key(key('j'));
            app.request_show(Instant::now(), Duration::ZERO);
        }
        assert_eq!(shows(&app), 1);
        let selected = app.selected.clone().unwrap();
        app.on_worker(WorkerMsg::Show { id: first.id, key: first.key.clone(), result: Ok(show_of(&first.key, "a")) });
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(shows(&app), 2);
        let next = last_request(&app);
        assert_eq!(next.key, selected);
        // Its answer in, the selected PR has its detail: nothing more is asked, nor for the PRs passed over.
        app.on_worker(WorkerMsg::Show { id: next.id, key: next.key.clone(), result: Ok(show_of(&next.key, "b")) });
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(shows(&app), 2);
        // A refresh while one runs: the next is asked for once it answers.
        app.handle_key(key('k'));
        app.request_show(Instant::now(), Duration::ZERO);
        let third = last_request(&app);
        refreshed(&mut app);
        app.handle_key(key('j'));
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!(shows(&app), 3);
        app.on_worker(WorkerMsg::Show { id: third.id, key: third.key.clone(), result: Err("down".into()) });
        app.request_show(Instant::now(), Duration::ZERO);
        assert_eq!((shows(&app), last_request(&app).key), (4, selected));
    }

    /// A `show` asked on the cached list that answers after the fresh list came is not taken as the fresh detail: the
    /// fresh one is asked for.
    #[test]
    fn a_show_asked_on_the_cached_list_does_not_stand_for_the_fresh_one() {
        let mut app = app();
        let key = app.selected.clone().unwrap();
        app.request_show(Instant::now(), Duration::ZERO);
        let cached = last_request(&app);
        refreshed(&mut app);
        app.on_worker(WorkerMsg::Show { id: cached.id, key: key.clone(), result: Ok(show_of(&key, "cached")) });
        app.effects.clear();
        app.request_show(Instant::now(), Duration::ZERO);
        let fresh = last_request(&app);
        assert_eq!(fresh.key, key);
        assert_ne!(fresh.id, cached.id);
    }

    /// The detail of a PR is asked with the account that listed it: one that is not the active account included.
    #[test]
    fn the_detail_is_asked_as_the_prs_account() {
        let mut app = app();
        let text = r#"{"schema":1,"accounts":[{"host":"github.com","user":"me","ok":true},
            {"host":"github.com","user":"alt","ok":true}],
            "prs":[{"key":"github.com/o/r#1","url":"https://github.com/o/r/pull/1","account":"alt"}]}"#;
        app.set_status(crate::model::parse_status(text).unwrap());
        app.request_show(Instant::now(), Duration::ZERO);
        let [Effect::LoadShow(req)] = &app.effects[..] else { panic!("{:?}", app.effects) };
        assert_eq!((req.key.as_str(), req.url.as_str()), ("github.com/o/r#1", "https://github.com/o/r/pull/1"));
        assert_eq!(req.account.as_deref(), Some("alt"));
    }

    #[test]
    fn detail_is_requested_once_the_selection_settles() {
        let mut app = app();
        let t = Instant::now();
        app.handle_key(key('j'));
        app.request_show(t, Duration::from_secs(3600));
        assert!(app.effects.is_empty());
        app.request_show(t, Duration::ZERO);
        assert!(matches!(&app.effects[..], [Effect::LoadShow(req)] if req.key == "github.com/acme/api#486"));
        app.request_show(t, Duration::ZERO);
        assert_eq!(app.effects.len(), 1);
    }
}
