//! The keymap: a key sequence and the focused pane give an action.
//!
//! Every action has a config name (`dash.keys`), a title (help, palette) and an area. The shepherd's drafts (`A`, `E`,
//! `X`) work on a draft on screen: in the Inbox view, and in the dashboard's Shepherd tab.

use crate::config::KeySpec;
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Action {
    MoveDown,
    MoveUp,
    First,
    Last,
    HalfPageDown,
    HalfPageUp,
    PrevGroup,
    NextGroup,
    /// `z`: fold or unfold the group under the cursor.
    Fold,
    /// `i`: the label, creator, rounds, sparkline and flags on each row.
    Info,
    /// `v`: the repository view or the lane view.
    LaneView,
    FocusNext,
    FocusPrev,
    TabOverview,
    TabRounds,
    TabFindings,
    TabThreads,
    TabShepherd,
    PrevTab,
    NextTab,
    Open,
    Back,
    Filter,
    Palette,
    Help,
    Refresh,
    Quit,
    /// `dash.model`: the model the rounds run with.
    SetModel,
    // Phase D2: actions and jobs.
    RunRound,
    Preview,
    AskAgent,
    Worktree,
    Delta,
    EditFinding,
    Shepherd,
    OpenBrowser,
    CopyUrl,
    Mute,
    /// `H`: put the PR on hold (a note), or off hold; on a lane's header, the lane.
    Hold,
    /// `L`: move the PR to a lane.
    MoveToLane,
    /// The palette's `:lanes`: no key.
    Lanes,
    /// The palette's `:mouse on`, `:mouse off`: no key.
    MouseOn,
    MouseOff,
    /// The palette's `:unmute`: no key.
    Unmute,
    /// The palette's `:mute-stale`: no key.
    MuteStale,
    Jobs,
    StopJob,
    ClearJobs,
    FollowLog,
    PostPreview,
    // Phase D3: inbox and shepherd drafts.
    Inbox,
    ApproveDraft,
    EditDraft,
    RejectDraft,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Area {
    Move,
    Views,
    Pr,
    Drafts,
    Jobs,
}

impl Area {
    pub fn title(self) -> &'static str {
        match self {
            Area::Move => "Move",
            Area::Views => "Views",
            Area::Pr => "Selected PR",
            Area::Drafts => "Shepherd drafts",
            Area::Jobs => "Jobs",
        }
    }
}

impl Action {
    pub const ALL: [Action; 54] = [
        Action::MoveDown,
        Action::MoveUp,
        Action::First,
        Action::Last,
        Action::HalfPageDown,
        Action::HalfPageUp,
        Action::PrevGroup,
        Action::NextGroup,
        Action::Fold,
        Action::Info,
        Action::LaneView,
        Action::FocusNext,
        Action::FocusPrev,
        Action::TabOverview,
        Action::TabRounds,
        Action::TabFindings,
        Action::TabThreads,
        Action::TabShepherd,
        Action::PrevTab,
        Action::NextTab,
        Action::Open,
        Action::Back,
        Action::Filter,
        Action::Palette,
        Action::Help,
        Action::Refresh,
        Action::Quit,
        Action::SetModel,
        Action::RunRound,
        Action::Preview,
        Action::AskAgent,
        Action::Worktree,
        Action::Delta,
        Action::EditFinding,
        Action::Shepherd,
        Action::OpenBrowser,
        Action::CopyUrl,
        Action::Mute,
        Action::Hold,
        Action::MoveToLane,
        Action::Lanes,
        Action::MouseOn,
        Action::MouseOff,
        Action::Unmute,
        Action::MuteStale,
        Action::Jobs,
        Action::StopJob,
        Action::ClearJobs,
        Action::FollowLog,
        Action::PostPreview,
        Action::Inbox,
        Action::ApproveDraft,
        Action::EditDraft,
        Action::RejectDraft,
    ];

    /// The name used in `dash.keys`.
    pub fn name(self) -> &'static str {
        use Action::*;
        match self {
            MoveDown => "move_down",
            MoveUp => "move_up",
            First => "first",
            Last => "last",
            HalfPageDown => "half_page_down",
            HalfPageUp => "half_page_up",
            PrevGroup => "prev_group",
            NextGroup => "next_group",
            Fold => "fold",
            Info => "info",
            LaneView => "lane_view",
            FocusNext => "focus_next",
            FocusPrev => "focus_prev",
            TabOverview => "tab_overview",
            TabRounds => "tab_rounds",
            TabFindings => "tab_findings",
            TabThreads => "tab_threads",
            TabShepherd => "tab_shepherd",
            PrevTab => "prev_tab",
            NextTab => "next_tab",
            Open => "open",
            Back => "back",
            Filter => "filter",
            Palette => "palette",
            Help => "help",
            Refresh => "refresh",
            Quit => "quit",
            SetModel => "set_model",
            RunRound => "run_round",
            Preview => "preview",
            AskAgent => "ask_agent",
            Worktree => "worktree",
            Delta => "delta",
            EditFinding => "edit_finding",
            Shepherd => "shepherd",
            OpenBrowser => "open_browser",
            CopyUrl => "copy_url",
            Mute => "mute",
            Hold => "hold",
            MoveToLane => "move_to_lane",
            Lanes => "lanes",
            MouseOn => "mouse_on",
            MouseOff => "mouse_off",
            Unmute => "unmute",
            MuteStale => "mute_stale",
            Jobs => "jobs",
            StopJob => "stop_job",
            ClearJobs => "clear_jobs",
            FollowLog => "follow_log",
            PostPreview => "post_preview",
            Inbox => "inbox",
            ApproveDraft => "approve_draft",
            EditDraft => "edit_draft",
            RejectDraft => "reject_draft",
        }
    }

    pub fn from_name(name: &str) -> Option<Action> {
        Action::ALL.into_iter().find(|a| a.name() == name)
    }

    /// What it does, for the help overlay and the palette.
    pub fn title(self) -> &'static str {
        use Action::*;
        match self {
            MoveDown => "Next row",
            MoveUp => "Previous row",
            First => "First row",
            Last => "Last row",
            HalfPageDown => "Half a page down",
            HalfPageUp => "Half a page up",
            PrevGroup => "Previous group",
            NextGroup => "Next group",
            Fold => "Fold or unfold the group",
            Info => "Show the label, creator, rounds, sparkline and flags on each row",
            LaneView => "By repository / by lane",
            FocusNext => "Focus list / detail",
            FocusPrev => "Focus detail / list",
            TabOverview => "Detail: Overview",
            TabRounds => "Detail: Rounds",
            TabFindings => "Detail: Findings",
            TabThreads => "Detail: Threads",
            TabShepherd => "Detail: Shepherd",
            PrevTab => "Previous detail tab",
            NextTab => "Next detail tab",
            Open => "Open the detail / the round",
            Back => "Back, close, clear the filter",
            Filter => "Filter the list",
            Palette => "Command palette",
            Help => "Help: every key",
            Refresh => "Refresh now",
            Quit => "Quit",
            SetModel => "Set the rounds' model (dash.model)",
            RunRound => "Run a review round",
            Preview => "Preview a round",
            AskAgent => "Ask an agent",
            Worktree => "Shell in the review worktree",
            Delta => "Delta since the last round",
            EditFinding => "Open the finding in $EDITOR",
            Shepherd => "Run the shepherd",
            OpenBrowser => "Open in the browser",
            CopyUrl => "Copy the PR URL",
            Mute => "Mute the PR (the config's ignore list)",
            Hold => "Put the PR or the lane on hold, with a note; or off hold",
            MoveToLane => "Move the PR to a lane",
            Lanes => "Lanes: rename, delete, reorder, new",
            MouseOn => "Mouse on: in the lane view, click, wheel, drag a PR onto a lane",
            MouseOff => "Mouse off: text is selected in both views",
            Unmute => "Unmute: remove an ignore entry",
            MuteStale => "Mute stale PRs: pick them, then mute them all",
            Jobs => "Jobs: running, queued, finished",
            StopJob => "Stop the job (or unqueue it)",
            ClearJobs => "Clear finished jobs",
            FollowLog => "Follow the log on or off",
            PostPreview => "Read or post a saved review preview",
            Inbox => "Shepherd inbox",
            ApproveDraft => "Approve the draft",
            EditDraft => "Edit the draft",
            RejectDraft => "Reject the draft",
        }
    }

    pub fn area(self) -> Area {
        use Action::*;
        match self {
            MoveDown | MoveUp | First | Last | HalfPageDown | HalfPageUp | PrevGroup | NextGroup | Fold | FocusNext
            | FocusPrev | TabOverview | TabRounds | TabFindings | TabThreads | TabShepherd | PrevTab | NextTab => {
                Area::Move
            }
            Back | Filter | Palette | Help | Refresh | Quit | SetModel | Inbox | Jobs | Info | LaneView | MouseOn
            | MouseOff => Area::Views,
            Open | RunRound | Preview | AskAgent | Worktree | Delta | EditFinding | Shepherd | OpenBrowser
            | CopyUrl | Mute | Hold | MoveToLane | Lanes | Unmute | MuteStale => Area::Pr,
            ApproveDraft | EditDraft | RejectDraft => Area::Drafts,
            StopJob | ClearJobs | FollowLog | PostPreview => Area::Jobs,
        }
    }
}

/// Which pane has the focus.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Focus {
    List,
    Detail,
    /// The Jobs view or a job's log.
    Jobs,
    /// The Inbox view.
    Inbox,
}

/// Where a binding applies.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Scope {
    Global,
    /// The list and the detail: the selected PR's actions.
    Dashboard,
    List,
    Detail,
    Jobs,
    /// The shepherd's drafts: the list and the detail (its Shepherd tab), and the Inbox view.
    Drafts,
}

impl Scope {
    fn applies(self, focus: Focus) -> bool {
        matches!(
            (self, focus),
            (Scope::Global, _)
                | (Scope::Dashboard, Focus::List | Focus::Detail)
                | (Scope::List, Focus::List)
                | (Scope::Detail, Focus::Detail)
                | (Scope::Jobs, Focus::Jobs)
                | (Scope::Drafts, Focus::List | Focus::Detail | Focus::Inbox)
        )
    }
}

/// One key press: a code and its modifiers. Shift is folded into the character for letters.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct KeyChord {
    pub code: KeyCode,
    pub mods: KeyModifiers,
}

impl KeyChord {
    pub const fn new(code: KeyCode, mods: KeyModifiers) -> KeyChord {
        KeyChord { code, mods }
    }

    pub const fn plain(c: char) -> KeyChord {
        KeyChord::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    pub fn from_event(ev: &KeyEvent) -> KeyChord {
        let mut mods = ev.modifiers & (KeyModifiers::CONTROL | KeyModifiers::ALT | KeyModifiers::SHIFT);
        let code = match ev.code {
            KeyCode::Char(c) => {
                mods.remove(KeyModifiers::SHIFT);
                // Terminals report ctrl+d as Char('d') with CONTROL; keep letters lowercase there.
                if mods.contains(KeyModifiers::CONTROL) { KeyCode::Char(c.to_ascii_lowercase()) } else { ev.code }
            }
            KeyCode::BackTab => {
                mods.remove(KeyModifiers::SHIFT);
                KeyCode::BackTab
            }
            other => other,
        };
        KeyChord { code, mods }
    }

    /// Parses one chord: `j`, `G`, `ctrl+d`, `shift+tab`, `enter`, `down`, `f5`, `space`.
    pub fn parse(s: &str) -> Result<KeyChord, String> {
        let mut mods = KeyModifiers::NONE;
        let parts: Vec<&str> = if s == "+" { vec!["+"] } else { s.split('+').collect() };
        let (last, prefix) = parts.split_last().ok_or_else(|| format!("empty key {s:?}"))?;
        for m in prefix {
            match m.to_ascii_lowercase().as_str() {
                "ctrl" | "control" | "c" => mods |= KeyModifiers::CONTROL,
                "alt" | "meta" | "m" => mods |= KeyModifiers::ALT,
                "shift" | "s" => mods |= KeyModifiers::SHIFT,
                other => return Err(format!("unknown modifier {other:?} in {s:?}")),
            }
        }
        let lower = last.to_ascii_lowercase();
        let code = match lower.as_str() {
            "enter" | "return" => KeyCode::Enter,
            "esc" | "escape" => KeyCode::Esc,
            "tab" if mods.contains(KeyModifiers::SHIFT) => {
                mods.remove(KeyModifiers::SHIFT);
                KeyCode::BackTab
            }
            "tab" => KeyCode::Tab,
            "backtab" => KeyCode::BackTab,
            "space" => KeyCode::Char(' '),
            "up" => KeyCode::Up,
            "down" => KeyCode::Down,
            "left" => KeyCode::Left,
            "right" => KeyCode::Right,
            "pageup" | "pgup" => KeyCode::PageUp,
            "pagedown" | "pgdn" => KeyCode::PageDown,
            "home" => KeyCode::Home,
            "end" => KeyCode::End,
            "backspace" => KeyCode::Backspace,
            "delete" | "del" => KeyCode::Delete,
            f if f.len() > 1 && f.starts_with('f') && f[1..].parse::<u8>().is_ok() => {
                KeyCode::F(f[1..].parse().unwrap_or(1))
            }
            _ => {
                let mut chars = last.chars();
                match (chars.next(), chars.next()) {
                    (Some(c), None) => {
                        if mods.contains(KeyModifiers::SHIFT) && c.is_ascii_alphabetic() {
                            mods.remove(KeyModifiers::SHIFT);
                            KeyCode::Char(c.to_ascii_uppercase())
                        } else if mods.contains(KeyModifiers::CONTROL) {
                            KeyCode::Char(c.to_ascii_lowercase())
                        } else {
                            KeyCode::Char(c)
                        }
                    }
                    _ => return Err(format!("unknown key {last:?} in {s:?}")),
                }
            }
        };
        let chord = KeyChord { code, mods };
        if chord.is_reserved() {
            return Err(format!("{s:?} is left to terminal multiplexers"));
        }
        Ok(chord)
    }

    /// `ctrl+b`, `ctrl+a` and `ctrl+space` are the usual multiplexer prefixes: never bound.
    pub fn is_reserved(&self) -> bool {
        self.mods == KeyModifiers::CONTROL && matches!(self.code, KeyCode::Char('a' | 'b' | ' '))
    }

    pub fn display(&self, ascii: bool) -> String {
        let mut out = String::new();
        if self.mods.contains(KeyModifiers::CONTROL) {
            out.push_str("ctrl+");
        }
        if self.mods.contains(KeyModifiers::ALT) {
            out.push_str("alt+");
        }
        if self.mods.contains(KeyModifiers::SHIFT) {
            out.push_str("shift+");
        }
        let name = match self.code {
            KeyCode::Char(' ') => "space".into(),
            KeyCode::Char(c) => c.to_string(),
            KeyCode::Enter => if ascii { "enter" } else { "⏎" }.into(),
            KeyCode::Esc => "esc".into(),
            KeyCode::Tab => "tab".into(),
            KeyCode::BackTab => "shift+tab".into(),
            KeyCode::Up => if ascii { "up" } else { "↑" }.into(),
            KeyCode::Down => if ascii { "down" } else { "↓" }.into(),
            KeyCode::Left => if ascii { "left" } else { "←" }.into(),
            KeyCode::Right => if ascii { "right" } else { "→" }.into(),
            KeyCode::PageUp => "pgup".into(),
            KeyCode::PageDown => "pgdn".into(),
            KeyCode::Home => "home".into(),
            KeyCode::End => "end".into(),
            KeyCode::Backspace => "backspace".into(),
            KeyCode::Delete => "del".into(),
            KeyCode::F(n) => format!("f{n}"),
            other => format!("{other:?}").to_lowercase(),
        };
        out.push_str(&name);
        out
    }
}

/// Parses a key sequence: `gg`, `g g`, `ctrl+d`, `shift+tab`. Several plain characters with no
/// `+` and no space form a sequence (`gg`); named keys (`enter`) are single keys.
pub fn parse_sequence(s: &str) -> Result<Vec<KeyChord>, String> {
    let s = s.trim();
    if s.is_empty() {
        return Err("empty key".into());
    }
    let tokens: Vec<&str> = s.split_whitespace().collect();
    if tokens.len() > 1 {
        return tokens.iter().map(|t| KeyChord::parse(t)).collect();
    }
    match KeyChord::parse(s) {
        Ok(c) => Ok(vec![c]),
        Err(e) => {
            if !s.contains('+') && s.chars().count() > 1 && s.chars().all(|c| c.is_ascii_graphic()) {
                s.chars().map(|c| KeyChord::parse(&c.to_string())).collect()
            } else {
                Err(e)
            }
        }
    }
}

pub fn display_sequence(keys: &[KeyChord], ascii: bool) -> String {
    let parts: Vec<String> = keys.iter().map(|k| k.display(ascii)).collect();
    if keys.iter().all(|k| matches!(k.code, KeyCode::Char(_)) && k.mods.is_empty()) {
        parts.concat()
    } else {
        parts.join(" ")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Binding {
    pub keys: Vec<KeyChord>,
    pub action: Action,
    pub scope: Scope,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lookup {
    Action(Action),
    /// The keys so far start a longer binding (`g` of `gg`).
    Pending,
    None,
}

#[derive(Debug, Clone)]
pub struct Keymap {
    bindings: Vec<Binding>,
}

fn default_bindings() -> &'static [(&'static str, Action, Scope)] {
    use Action::*;
    use Scope::*;
    &[
        ("j", MoveDown, Global),
        ("down", MoveDown, Global),
        ("k", MoveUp, Global),
        ("up", MoveUp, Global),
        ("gg", First, Global),
        ("home", First, Global),
        ("G", Last, Global),
        ("end", Last, Global),
        ("ctrl+d", HalfPageDown, Global),
        ("pagedown", HalfPageDown, Global),
        ("ctrl+u", HalfPageUp, Global),
        ("pageup", HalfPageUp, Global),
        ("[", PrevGroup, Global),
        ("]", NextGroup, Global),
        ("z", Fold, Dashboard),
        ("i", Info, Dashboard),
        ("v", LaneView, Dashboard),
        ("tab", FocusNext, Global),
        ("shift+tab", FocusPrev, Global),
        ("1", TabOverview, Global),
        ("2", TabRounds, Global),
        ("3", TabFindings, Global),
        ("4", TabThreads, Global),
        ("5", TabShepherd, Global),
        // Keep the detail-only bindings first: custom prev_tab/next_tab keys retain that scope.
        ("h", PrevTab, Detail),
        ("left", PrevTab, Dashboard),
        ("l", NextTab, Detail),
        ("right", NextTab, Dashboard),
        ("enter", Open, Global),
        ("esc", Back, Global),
        ("/", Filter, Global),
        (":", Palette, Global),
        ("?", Help, Global),
        ("R", Refresh, Global),
        ("q", Quit, Global),
        ("m", SetModel, Global),
        ("r", RunRound, Dashboard),
        ("p", Preview, Dashboard),
        ("a", AskAgent, Dashboard),
        ("w", Worktree, Dashboard),
        ("d", Delta, Dashboard),
        ("e", EditFinding, Dashboard),
        ("o", OpenBrowser, Dashboard),
        ("y", CopyUrl, Dashboard),
        ("x", Mute, Dashboard),
        ("H", Hold, Dashboard),
        ("L", MoveToLane, Dashboard),
        ("s", Shepherd, Dashboard),
        ("A", ApproveDraft, Scope::Drafts),
        ("E", EditDraft, Scope::Drafts),
        ("X", RejectDraft, Scope::Drafts),
        ("I", Inbox, Global),
        ("J", Action::Jobs, Global),
        ("K", StopJob, Scope::Jobs),
        ("c", ClearJobs, Scope::Jobs),
        ("F", FollowLog, Scope::Jobs),
        ("P", PostPreview, Scope::Jobs),
    ]
}

impl Default for Keymap {
    fn default() -> Self {
        let bindings = default_bindings()
            .iter()
            .copied()
            .map(|(k, action, scope)| Binding { keys: parse_sequence(k).expect("default keys parse"), action, scope })
            .collect();
        Keymap { bindings }
    }
}

impl Keymap {
    /// The defaults with `dash.keys` applied. An entry replaces every default key of its action;
    /// a key taken from another action is removed there. Returns warnings for bad entries.
    pub fn with_overrides(overrides: &BTreeMap<String, KeySpec>) -> (Keymap, Vec<String>) {
        let mut map = Keymap::default();
        let mut warnings = Vec::new();
        for (name, spec) in overrides {
            let Some(action) = Action::from_name(name) else {
                warnings.push(format!("dash.keys: unknown action {name:?}"));
                continue;
            };
            let mut seqs = Vec::new();
            for k in spec.keys() {
                match parse_sequence(k) {
                    Ok(seq) => seqs.push(seq),
                    Err(e) => warnings.push(format!("dash.keys.{name}: {e}")),
                }
            }
            if seqs.is_empty() {
                continue;
            }
            // Another override may have taken this action's first default key, or all of its keys.
            let scope = default_bindings().iter().find(|b| b.1 == action).map_or(Scope::Global, |b| b.2);
            map.bindings.retain(|b| b.action != action && !seqs.contains(&b.keys));
            for keys in seqs {
                map.bindings.push(Binding { keys, action, scope });
            }
        }
        (map, warnings)
    }

    pub fn lookup(&self, seq: &[KeyChord], focus: Focus) -> Lookup {
        let candidates = self.bindings.iter().filter(|b| b.scope.applies(focus));
        let mut exact: Option<&Binding> = None;
        let mut longer = false;
        for b in candidates {
            if b.keys == seq {
                // A binding for the focused pane wins over a global one.
                if exact.is_none_or(|e| e.scope == Scope::Global && b.scope != Scope::Global) {
                    exact = Some(b);
                }
            } else if b.keys.len() > seq.len() && b.keys.starts_with(seq) {
                longer = true;
            }
        }
        match (exact, longer) {
            (Some(b), _) => Lookup::Action(b.action),
            (None, true) => Lookup::Pending,
            (None, false) => Lookup::None,
        }
    }

    pub fn bindings(&self) -> &[Binding] {
        &self.bindings
    }

    /// Every key sequence of an action, in definition order.
    pub fn keys_for(&self, action: Action) -> Vec<&[KeyChord]> {
        self.bindings.iter().filter(|b| b.action == action).map(|b| b.keys.as_slice()).collect()
    }

    /// The first key of an action, for hints (`?`, footer, palette).
    pub fn hint(&self, action: Action, ascii: bool) -> Option<String> {
        self.keys_for(action).first().map(|k| display_sequence(k, ascii))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seq(s: &str) -> Vec<KeyChord> {
        parse_sequence(s).unwrap()
    }

    #[test]
    fn parses_keys() {
        assert_eq!(seq("j"), vec![KeyChord::plain('j')]);
        assert_eq!(seq("G"), vec![KeyChord::plain('G')]);
        assert_eq!(seq("shift+g"), vec![KeyChord::plain('G')]);
        assert_eq!(seq("ctrl+d"), vec![KeyChord::new(KeyCode::Char('d'), KeyModifiers::CONTROL)]);
        assert_eq!(seq("shift+tab"), vec![KeyChord::new(KeyCode::BackTab, KeyModifiers::NONE)]);
        assert_eq!(seq("gg"), vec![KeyChord::plain('g'), KeyChord::plain('g')]);
        assert_eq!(seq("g g"), seq("gg"));
        assert_eq!(seq("enter"), vec![KeyChord::new(KeyCode::Enter, KeyModifiers::NONE)]);
        assert_eq!(seq("f5"), vec![KeyChord::new(KeyCode::F(5), KeyModifiers::NONE)]);
        assert!(parse_sequence("hyper+x").is_err());
    }

    #[test]
    fn multiplexer_prefixes_are_refused() {
        for k in ["ctrl+b", "ctrl+a", "ctrl+space"] {
            assert!(parse_sequence(k).is_err(), "{k}");
        }
    }

    #[test]
    fn events_normalize_shift_and_ctrl() {
        let ev = KeyEvent::new(KeyCode::Char('G'), KeyModifiers::SHIFT);
        assert_eq!(KeyChord::from_event(&ev), KeyChord::plain('G'));
        let ev = KeyEvent::new(KeyCode::BackTab, KeyModifiers::SHIFT);
        assert_eq!(KeyChord::from_event(&ev), KeyChord::new(KeyCode::BackTab, KeyModifiers::NONE));
        let ev = KeyEvent::new(KeyCode::Char('D'), KeyModifiers::CONTROL | KeyModifiers::SHIFT);
        assert_eq!(KeyChord::from_event(&ev), KeyChord::new(KeyCode::Char('d'), KeyModifiers::CONTROL));
    }

    #[test]
    fn key_and_focus_give_an_action() {
        let map = Keymap::default();
        assert_eq!(map.lookup(&seq("j"), Focus::List), Lookup::Action(Action::MoveDown));
        assert_eq!(map.lookup(&seq("j"), Focus::Detail), Lookup::Action(Action::MoveDown));
        assert_eq!(map.lookup(&seq("l"), Focus::Detail), Lookup::Action(Action::NextTab));
        assert_eq!(map.lookup(&seq("l"), Focus::List), Lookup::None);
        assert_eq!(map.lookup(&seq("g"), Focus::List), Lookup::Pending);
        assert_eq!(map.lookup(&seq("gg"), Focus::List), Lookup::Action(Action::First));
        assert_eq!(map.lookup(&seq("ctrl+d"), Focus::List), Lookup::Action(Action::HalfPageDown));
        assert_eq!(map.lookup(&seq("3"), Focus::List), Lookup::Action(Action::TabFindings));
        assert_eq!(map.lookup(&seq("R"), Focus::Detail), Lookup::Action(Action::Refresh));
    }

    #[test]
    fn tab_arrows_work_in_both_dashboard_panes_only() {
        let map = Keymap::default();
        for (arrow, letter, action) in [("left", "h", Action::PrevTab), ("right", "l", Action::NextTab)] {
            for focus in [Focus::List, Focus::Detail] {
                assert_eq!(map.lookup(&seq(arrow), focus), Lookup::Action(action));
            }
            for focus in [Focus::Jobs, Focus::Inbox] {
                assert_eq!(map.lookup(&seq(arrow), focus), Lookup::None);
            }
            assert_eq!(map.lookup(&seq(letter), Focus::List), Lookup::None);
            assert_eq!(map.lookup(&seq(letter), Focus::Detail), Lookup::Action(action));
        }
    }

    #[test]
    fn tab_remaps_keep_detail_scope_when_another_action_takes_the_letter() {
        for (name, letter, arrow, action) in
            [("prev_tab", "h", "left", Action::PrevTab), ("next_tab", "l", "right", Action::NextTab)]
        {
            let overrides =
                BTreeMap::from([("help".into(), KeySpec::One(letter.into())), (name.into(), KeySpec::One("b".into()))]);
            let (map, warnings) = Keymap::with_overrides(&overrides);
            assert!(warnings.is_empty(), "{warnings:?}");
            assert_eq!(map.lookup(&seq(letter), Focus::List), Lookup::Action(Action::Help));
            assert_eq!(map.lookup(&seq("b"), Focus::Detail), Lookup::Action(action));
            assert_eq!(map.lookup(&seq("b"), Focus::List), Lookup::None, "{name}");
            assert_eq!(map.lookup(&seq(arrow), Focus::Detail), Lookup::None);
        }
    }

    #[test]
    fn job_keys() {
        let map = Keymap::default();
        for focus in [Focus::List, Focus::Detail] {
            assert_eq!(map.lookup(&seq("r"), focus), Lookup::Action(Action::RunRound));
            assert_eq!(map.lookup(&seq("p"), focus), Lookup::Action(Action::Preview));
            assert_eq!(map.lookup(&seq("J"), focus), Lookup::Action(Action::Jobs));
            // The Jobs view's own keys do nothing on the dashboard.
            for k in ["K", "c", "F"] {
                assert_eq!(map.lookup(&seq(k), focus), Lookup::None, "{k}");
            }
        }
        assert_eq!(map.lookup(&seq("K"), Focus::Jobs), Lookup::Action(Action::StopJob));
        assert_eq!(map.lookup(&seq("c"), Focus::Jobs), Lookup::Action(Action::ClearJobs));
        assert_eq!(map.lookup(&seq("F"), Focus::Jobs), Lookup::Action(Action::FollowLog));
        assert_eq!(map.lookup(&seq("J"), Focus::Jobs), Lookup::Action(Action::Jobs));
        assert_eq!(map.lookup(&seq("G"), Focus::Jobs), Lookup::Action(Action::Last));
        assert_eq!(map.lookup(&seq("enter"), Focus::Jobs), Lookup::Action(Action::Open));
        // A PR's actions are not the Jobs view's.
        assert_eq!(map.lookup(&seq("r"), Focus::Jobs), Lookup::None);
        assert_eq!(map.lookup(&seq("p"), Focus::Jobs), Lookup::None);
        // An override keeps the action's scope.
        let mut o = BTreeMap::new();
        o.insert("stop_job".to_string(), KeySpec::One("x".into()));
        let (map, _) = Keymap::with_overrides(&o);
        assert_eq!(map.lookup(&seq("x"), Focus::Jobs), Lookup::Action(Action::StopJob));
        assert_eq!(map.lookup(&seq("x"), Focus::List), Lookup::None);
    }

    #[test]
    fn a_prs_action_keys() {
        let map = Keymap::default();
        let keys = [
            ("a", Action::AskAgent),
            ("w", Action::Worktree),
            ("d", Action::Delta),
            ("e", Action::EditFinding),
            ("o", Action::OpenBrowser),
            ("y", Action::CopyUrl),
            ("x", Action::Mute),
            ("H", Action::Hold),
            ("L", Action::MoveToLane),
            ("v", Action::LaneView),
            ("z", Action::Fold),
            ("i", Action::Info),
            ("s", Action::Shepherd),
        ];
        for (k, action) in keys {
            for focus in [Focus::List, Focus::Detail] {
                assert_eq!(map.lookup(&seq(k), focus), Lookup::Action(action), "{k}");
            }
            // Not in the Jobs view: K, c and F are its keys, and a PR's action does nothing there.
            assert_eq!(map.lookup(&seq(k), Focus::Jobs), Lookup::None, "{k}");
        }
        assert!(map.keys_for(Action::Unmute).is_empty(), "the palette's :unmute has no key");
        assert!(map.keys_for(Action::MuteStale).is_empty(), "the palette's :mute-stale has no key");
        assert!(map.keys_for(Action::Lanes).is_empty(), "the palette's :lanes has no key");
        assert!(map.keys_for(Action::MouseOn).is_empty() && map.keys_for(Action::MouseOff).is_empty(), ":mouse");
        // One in dash.keys: mute_stale, as the other actions.
        let mut o = BTreeMap::new();
        o.insert("mute_stale".to_string(), KeySpec::One("M".into()));
        let (map, warnings) = Keymap::with_overrides(&o);
        assert!(warnings.is_empty(), "{warnings:?}");
        assert_eq!(map.lookup(&seq("M"), Focus::List), Lookup::Action(Action::MuteStale));
        assert_eq!(Action::from_name("mute_stale"), Some(Action::MuteStale));
    }

    /// `m` sets the rounds' model anywhere (it is not a PR's): in the list, the detail and the Jobs view.
    #[test]
    fn the_model_key() {
        let map = Keymap::default();
        for focus in [Focus::List, Focus::Detail, Focus::Jobs] {
            assert_eq!(map.lookup(&seq("m"), focus), Lookup::Action(Action::SetModel));
        }
        assert_eq!(Action::from_name("set_model"), Some(Action::SetModel));
    }

    /// `I` opens the inbox from anywhere; in the Inbox view the moves, the views and the drafts' keys work, a PR's
    /// actions and the Jobs view's keys do not.
    #[test]
    fn inbox_keys() {
        let map = Keymap::default();
        for focus in [Focus::List, Focus::Detail, Focus::Jobs, Focus::Inbox] {
            assert_eq!(map.lookup(&seq("I"), focus), Lookup::Action(Action::Inbox));
        }
        assert_eq!(map.lookup(&seq("j"), Focus::Inbox), Lookup::Action(Action::MoveDown));
        assert_eq!(map.lookup(&seq("J"), Focus::Inbox), Lookup::Action(Action::Jobs));
        assert_eq!(map.lookup(&seq("esc"), Focus::Inbox), Lookup::Action(Action::Back));
        for k in ["r", "p", "a", "x", "K", "c"] {
            assert_eq!(map.lookup(&seq(k), Focus::Inbox), Lookup::None, "{k}");
        }
    }

    /// The drafts' keys, `A`, `E` and `X`: in the list, the detail and the inbox (they act on a draft on screen), not
    /// in the Jobs view. Every action has a key but `:unmute`, `:mute-stale`, `:lanes` and `:mouse`; none is a
    /// multiplexer prefix.
    #[test]
    fn draft_keys_and_every_action_bound() {
        let map = Keymap::default();
        for (k, action) in [("A", Action::ApproveDraft), ("E", Action::EditDraft), ("X", Action::RejectDraft)] {
            for focus in [Focus::List, Focus::Detail, Focus::Inbox] {
                assert_eq!(map.lookup(&seq(k), focus), Lookup::Action(action), "{k}");
            }
            assert_eq!(map.lookup(&seq(k), Focus::Jobs), Lookup::None, "{k}");
        }
        for a in Action::ALL.into_iter().filter(|a| {
            !matches!(a, Action::Unmute | Action::MuteStale | Action::Lanes | Action::MouseOn | Action::MouseOff)
        }) {
            assert!(!map.keys_for(a).is_empty(), "{a:?}");
        }
        for b in map.bindings() {
            assert!(!b.keys.iter().any(KeyChord::is_reserved));
        }
    }

    #[test]
    fn config_overrides_replace_keys() {
        let mut o = BTreeMap::new();
        o.insert("move_down".to_string(), KeySpec::Many(vec!["n".into(), "down".into()]));
        o.insert("refresh".to_string(), KeySpec::One("j".into()));
        o.insert("reject_draft".to_string(), KeySpec::One("ctrl+x".into()));
        o.insert("inbox".to_string(), KeySpec::Many(vec!["i".into(), "g i".into()]));
        o.insert("bogus".to_string(), KeySpec::One("z".into()));
        o.insert("help".to_string(), KeySpec::One("ctrl+b".into()));
        let (map, warnings) = Keymap::with_overrides(&o);
        assert_eq!(map.lookup(&seq("n"), Focus::List), Lookup::Action(Action::MoveDown));
        assert_eq!(map.lookup(&seq("j"), Focus::List), Lookup::Action(Action::Refresh));
        assert_eq!(map.lookup(&seq("R"), Focus::List), Lookup::None);
        // The drafts' actions and the inbox take keys as the others do, in their own scope.
        assert_eq!(map.lookup(&seq("ctrl+x"), Focus::Inbox), Lookup::Action(Action::RejectDraft));
        assert_eq!(map.lookup(&seq("X"), Focus::Inbox), Lookup::None);
        assert_eq!(map.lookup(&seq("gi"), Focus::Jobs), Lookup::Action(Action::Inbox));
        assert_eq!(map.lookup(&seq("i"), Focus::List), Lookup::Action(Action::Inbox));
        assert_eq!(map.lookup(&seq("I"), Focus::List), Lookup::None);
        // A bad entry keeps the default key.
        assert_eq!(map.lookup(&seq("?"), Focus::List), Lookup::Action(Action::Help));
        assert_eq!(warnings.len(), 2, "{warnings:?}");
    }

    #[test]
    fn every_action_has_a_unique_name() {
        use std::collections::HashSet;
        let names: HashSet<_> = Action::ALL.iter().map(|a| a.name()).collect();
        assert_eq!(names.len(), Action::ALL.len());
        for a in Action::ALL {
            assert_eq!(Action::from_name(a.name()), Some(a));
        }
    }
}
