//! The mouse, in the lane view only: the repository view leaves it to the terminal, so that its text can be selected
//! (`:mouse off` leaves it to the terminal in both, for the session; `dash.mouse: false` from the start). A click
//! selects a row (and focuses the list, or the detail); the wheel moves the cursor over the list, or scrolls the
//! detail. A PR dragged onto a lane (its header or one of its rows; a held lane's too, which holds it) or NO LANE moves
//! there: the edit `L` makes, through `organize`. While it is dragged, its row is marked and a line under the target's
//! header says where it goes; esc cancels. Dropped on ON HOLD (or a PR held on its own) it says to drop it on a lane;
//! on its own lane, or off the list, nothing happens.

use crate::app::{App, LayoutMode, Mode, View};
use crate::grouping::{GroupId, Grouping, ListRow};
use crate::keys::{Action, Focus};
use crossterm::event::{KeyCode, KeyEvent, MouseButton, MouseEvent, MouseEventKind};
use ratatui::layout::Rect;

/// What turns the terminal's mouse reports on: presses, releases and drags (1000, 1002), in SGR's form (1006) and
/// urxvt's (1015). Not every motion (1003, as crossterm's `EnableMouseCapture` asks): the pointer moving over the
/// screen would wake the loop.
pub const CAPTURE_ON: &str = "\x1b[?1000h\x1b[?1002h\x1b[?1015h\x1b[?1006h";
/// And off: crossterm's `DisableMouseCapture`, every mode.
pub const CAPTURE_OFF: &str = "\x1b[?1006l\x1b[?1015l\x1b[?1003l\x1b[?1002l\x1b[?1000l";

/// What a drag says when the list was drawn elsewhere since it started.
const MOVED: &str = "The list moved: drag again";

/// One line of the list on screen: a row, the drag's marker under its target's header, or the blank line above a
/// group's header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ListLine {
    Row(usize),
    Marker,
    Gap,
}

/// Where a dragged PR goes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DropTarget {
    Lane(String),
    NoLane,
    /// ON HOLD's header, or a PR held on its own: no lane there.
    Refused,
}

/// What a line of the list showed when it was drawn: a PR (its key, and the group it was shown in), a group's header,
/// or the drag's marker (the target it showed). By what it is, not its row: a refresh may rebuild the rows before the
/// next frame, and a press or a drop is on what was seen.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Hit {
    Pr(String, GroupId),
    Header(GroupId),
    Marker(Option<DropTarget>),
    /// A row whose PR is gone: nothing.
    Blank,
}

/// A PR being dragged: its key, where it would go now (`None`: nowhere, its own lane, or off the list), where the
/// pointer was when that was found, and where the list was drawn when it started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Drag {
    pub key: String,
    pub target: Option<DropTarget>,
    at: (u16, u16),
    list: Option<Rect>,
}

/// The left button down on a line: the screen row, and the PR's key on a PR's row.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Press {
    y: u16,
    key: Option<String>,
}

/// The mouse's session state, and where the last frame drew the list and the detail.
#[derive(Debug, Clone, Default)]
pub struct MouseState {
    /// `:mouse off` (or `dash.mouse: false`): no capture anywhere.
    pub off: bool,
    press: Option<Press>,
    pub drag: Option<Drag>,
    /// The list's area and what its lines showed, from the top (`visible_lines`), as last drawn.
    pub list: Option<(Rect, Vec<Hit>)>,
    pub detail: Option<Rect>,
    /// A job's toast, drawn over them after: nothing under the pointer there.
    pub toast: Option<Rect>,
}

impl MouseState {
    pub fn new(on: bool) -> MouseState {
        MouseState { off: !on, ..MouseState::default() }
    }

    fn cancel(&mut self) {
        self.press = None;
        self.drag = None;
    }

    /// What the list showed at the screen row `y` (and column `x`): nothing under a toast.
    pub fn list_line(&self, x: u16, y: u16) -> Option<&Hit> {
        let (area, lines) = self.list.as_ref()?;
        if !area.contains((x, y).into()) || self.covered(x, y) {
            return None;
        }
        lines.get(usize::from(y - area.y))
    }

    /// A frame drew a blank line where the drag's pointer rests (a refresh moved a group there): its target is gone,
    /// as a release there drops nothing, so the marker and the footer stop promising one.
    pub fn forget_target_on_blank(&mut self) {
        let Some((x, y)) = self.drag.as_ref().map(|d| d.at) else { return };
        if self.list_line(x, y) == Some(&Hit::Blank)
            && let Some(drag) = self.drag.as_mut()
        {
            drag.target = None;
        }
    }

    /// Whether a toast covers the point.
    fn covered(&self, x: u16, y: u16) -> bool {
        self.toast.is_some_and(|t| t.contains((x, y).into()))
    }

    /// Whether the detail, not covered, is at the point.
    fn on_detail(&self, x: u16, y: u16) -> bool {
        self.detail.is_some_and(|r| r.contains((x, y).into())) && !self.covered(x, y)
    }
}

/// The lines a list of `len` rows shows in `height` lines from the row `offset`: a blank line before each row `gap`
/// says (a group's header), but not at the top; the marker after the row `marker` (a drag's target header) when it is
/// in view.
pub fn visible_lines(
    len: usize,
    offset: usize,
    height: usize,
    marker: Option<usize>,
    gap: impl Fn(usize) -> bool,
) -> Vec<ListLine> {
    let mut out = Vec::with_capacity(height);
    for row in offset..len {
        if row > offset && gap(row) && out.len() < height {
            out.push(ListLine::Gap);
        }
        if out.len() >= height {
            break;
        }
        out.push(ListLine::Row(row));
        if marker == Some(row) && out.len() < height {
            out.push(ListLine::Marker);
        }
    }
    out
}

impl App {
    /// Whether the terminal reports the mouse: in the lane view of the dashboard, unless `:mouse off`.
    pub fn mouse_capture(&self) -> bool {
        !self.mouse.off && self.view == View::Dashboard && self.grouping == Grouping::Lane
    }

    /// What the lines `lines` of the list show, as the mouse finds them (`MouseState::list`).
    pub fn list_hits(&self, lines: &[ListLine]) -> Vec<Hit> {
        let hit = |line: &ListLine| match line {
            ListLine::Marker => Hit::Marker(self.mouse.drag.as_ref().and_then(|d| d.target.clone())),
            ListLine::Gap => Hit::Blank,
            ListLine::Row(r) => match self.rows.get(*r) {
                Some(ListRow::Header(h)) => Hit::Header(h.id.clone()),
                Some(ListRow::Pr(i)) => match self.pr(*i) {
                    Some(pr) => Hit::Pr(pr.key.clone(), GroupId::of(pr, self.grouping)),
                    None => Hit::Blank,
                },
                None => Hit::Blank,
            },
        };
        lines.iter().map(hit).collect()
    }

    /// `:mouse on`, `:mouse off`, for the session.
    pub(crate) fn set_mouse(&mut self, on: bool) {
        self.mouse.off = !on;
        self.mouse.cancel();
        self.info(if on {
            "Mouse on in the lane view: click, wheel, drag a PR onto a lane (v; :mouse off)"
        } else {
            "Mouse off: the terminal selects text in both views (:mouse on)"
        });
    }

    /// A key during a drag ends it: esc only cancels it (taken), another key acts too.
    pub(crate) fn mouse_key(&mut self, ev: &KeyEvent) -> bool {
        let dragging = self.mouse.drag.is_some();
        self.mouse.cancel();
        dragging && ev.code == KeyCode::Esc
    }

    /// The header the drag's marker goes under: its target lane's, or NO LANE's.
    pub fn drag_marker_row(&self) -> Option<usize> {
        let id = match self.mouse.drag.as_ref()?.target.as_ref()? {
            DropTarget::Lane(name) => {
                let held = self.lane_held(name);
                if held { GroupId::HeldLane(name.clone()) } else { GroupId::Lane(name.clone()) }
            }
            DropTarget::NoLane => GroupId::NoLane,
            DropTarget::Refused => return None,
        };
        self.rows.iter().position(|r| matches!(r, ListRow::Header(h) if h.id == id))
    }

    pub fn handle_mouse(&mut self, ev: MouseEvent) {
        if !self.mouse_capture() || self.mode != Mode::Normal || self.dialog.is_some() {
            self.mouse.cancel();
            return;
        }
        let (x, y) = (ev.column, ev.row);
        match ev.kind {
            MouseEventKind::Down(MouseButton::Left) => self.mouse_down(x, y),
            MouseEventKind::Drag(MouseButton::Left) => self.mouse_drag(x, y),
            MouseEventKind::Up(MouseButton::Left) => self.mouse_up(x, y),
            MouseEventKind::ScrollDown => self.wheel(x, y, 1),
            MouseEventKind::ScrollUp => self.wheel(x, y, -1),
            _ => {}
        }
    }

    /// A press on a row selects it (a header the cursor stops on too), and focuses the list; on the detail, focuses
    /// it (as `tab`, which reads the turn it shows).
    fn mouse_down(&mut self, x: u16, y: u16) {
        self.mouse.cancel();
        let on_detail = self.mouse.on_detail(x, y);
        if on_detail {
            let beside = self.layout() != LayoutMode::Narrow;
            if beside && self.focus == Focus::List && self.selected.is_some() {
                self.dispatch(Action::FocusNext);
            }
            return;
        }
        let Some(hit) = self.mouse.list_line(x, y).cloned() else { return };
        let row = match &hit {
            Hit::Pr(key, _) => self.row_of_key(key),
            Hit::Header(id) => self.row_of_group(id),
            Hit::Marker(_) | Hit::Blank => None,
        };
        let Some(row) = row.filter(|r| self.is_selectable(*r)) else { return };
        // As a key's move: the cursor is where it was put, not on a lane an edit asked it to follow.
        self.follow = None;
        self.select_row(Some(row));
        // The list's pane, whatever the layout was when the focus left it (`tab` would open the detail when narrow).
        self.focus = Focus::List;
        let key = match hit {
            Hit::Pr(key, _) => Some(key),
            _ => None,
        };
        self.mouse.press = Some(Press { y, key });
    }

    /// The button moved: once off the pressed line, a PR's row is dragged (when the lanes can be edited: else it says
    /// why, and nothing is dragged); its target follows the pointer.
    fn mouse_drag(&mut self, x: u16, y: u16) {
        let Some(Press { y: from, key: Some(key) }) = self.mouse.press.clone() else { return };
        if self.mouse.drag.is_none() {
            if y == from {
                return;
            }
            if !self.lanes_editable("dragging moves PRs") {
                self.mouse.cancel();
                return;
            }
            let list = self.mouse.list.as_ref().map(|(area, _)| *area);
            self.mouse.drag = Some(Drag { key, target: None, at: (x, y), list });
        }
        if self.list_moved() {
            return;
        }
        self.retarget(x, y);
    }

    /// Whether the list was drawn elsewhere since the drag started (a resize): the drag is cancelled, and says so; what
    /// it pointed at is not where it was.
    fn list_moved(&mut self) -> bool {
        let Some(drag) = self.mouse.drag.as_ref() else { return false };
        // Its top and width: its height changes as the message line comes and goes (an info's 5 s, a poll's error),
        // which moves no line; a resize's is `resize`'s.
        let place = |r: Option<Rect>| r.map(|r| (r.x, r.y, r.width));
        if place(self.mouse.list.as_ref().map(|(area, _)| *area)) == place(drag.list) {
            return false;
        }
        self.mouse.cancel();
        self.info(MOVED);
        true
    }

    /// A terminal resize: the list is drawn elsewhere, and a drag (or a press) on it ends, before any report that would
    /// point at the frame drawn before.
    pub fn resize(&mut self, width: u16, height: u16) {
        self.size = (width, height);
        if self.mouse.drag.is_some() {
            self.info(MOVED);
        }
        self.mouse.cancel();
    }

    /// The drag's target under the pointer at `x`, `y`, in the last frame drawn: the marker's, the one it showed.
    fn retarget(&mut self, x: u16, y: u16) {
        let Some(key) = self.mouse.drag.as_ref().map(|d| d.key.clone()) else { return };
        let target = match self.mouse.list_line(x, y).cloned() {
            Some(Hit::Marker(target)) => target,
            Some(Hit::Pr(_, group) | Hit::Header(group)) => self.drop_target(group, &key),
            Some(Hit::Blank) | None => None,
        };
        if let Some(drag) = self.mouse.drag.as_mut() {
            drag.target = target;
            drag.at = (x, y);
        }
    }

    /// The button up: a drag drops its PR on its target. Where the last move left the pointer, the target it showed
    /// stays: the frame drawn since moved the marker, not the pointer, and what is under it now is not what was seen.
    /// Elsewhere (off the list too), what the last frame showed there.
    fn mouse_up(&mut self, x: u16, y: u16) {
        if self.list_moved() {
            self.mouse.press = None;
            return;
        }
        // A blank line (above a group) is no place to drop on, whatever the last move showed.
        let in_list = self.mouse.list_line(x, y).is_some_and(|hit| *hit != Hit::Blank);
        if self.mouse.drag.as_ref().is_some_and(|d| d.at != (x, y) || !in_list) {
            self.retarget(x, y);
        }
        let drag = self.mouse.drag.take();
        self.mouse.press = None;
        let Some(Drag { key, target: Some(target), .. }) = drag else { return };
        let lane = match target {
            DropTarget::Lane(lane) => Some(lane),
            DropTarget::NoLane => None,
            DropTarget::Refused => return self.warn("Drop it on a lane or NO LANE (H puts a PR on hold)"),
        };
        // `L`'s edit, refused as `L` is (no config, fixtures, an older CLI; an edit under way). A lane of the list,
        // renamed or deleted since: refused, not made again (no `create`).
        if self.lanes_editable("dragging moves PRs") {
            self.move_to_lane(key, lane, false);
        }
    }

    /// Where the PR `key` goes dropped on the group: a lane's header or row (a held lane's too: moved there, it is held
    /// with it), NO LANE's, or ON HOLD's (refused: no lane there). Its own lane: nowhere.
    pub fn drop_target(&self, group: GroupId, key: &str) -> Option<DropTarget> {
        let pr = self.status.as_ref()?.find(key)?;
        let target = match group {
            GroupId::Lane(name) | GroupId::HeldLane(name) => DropTarget::Lane(name),
            GroupId::NoLane => DropTarget::NoLane,
            GroupId::OnHold => DropTarget::Refused,
            GroupId::Repo { .. } => return None,
        };
        let own = match (&target, pr.lane.as_deref()) {
            (DropTarget::Lane(name), Some(lane)) => unicase::eq(name.as_str(), lane),
            (DropTarget::NoLane, None) => true,
            _ => false,
        };
        (!own).then_some(target)
    }

    /// The wheel: over the list, the cursor a row; over the detail, as `j`/`k` there.
    fn wheel(&mut self, x: u16, y: u16, delta: isize) {
        if self.mouse.on_detail(x, y) {
            if self.selected.is_some() {
                self.detail_move(delta);
            }
        } else if self.mouse.list.as_ref().is_some_and(|(r, _)| r.contains((x, y).into())) && !self.mouse.covered(x, y)
        {
            self.move_by(delta);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Config;
    use crate::keys::Focus;
    use crate::keys::Keymap;
    use crate::model::parse_status;
    use crate::theme::{Mode as ThemeMode, Theme};
    use ListLine::{Gap, Marker, Row};

    /// The screen line, from the list's top, that shows the row `row`.
    fn line_of(lines: &[ListLine], row: usize) -> u16 {
        lines.iter().position(|l| *l == Row(row)).expect("the row is drawn") as u16
    }
    use crossterm::event::{KeyModifiers, MouseEvent};

    fn app() -> App {
        let text = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/status.json")).unwrap();
        let mut app = App::new(Config::default(), Theme::new(ThemeMode::Dark, "cyan", true, false), Keymap::default());
        app.set_status(parse_status(&text).unwrap());
        app
    }

    fn key(c: char) -> KeyEvent {
        KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    fn mouse(kind: MouseEventKind, x: u16, y: u16) -> MouseEvent {
        MouseEvent { kind, column: x, row: y, modifiers: KeyModifiers::NONE }
    }

    /// The row of the PR `n` (its number).
    fn row_of(app: &App, n: &str) -> usize {
        let k = |r: &ListRow| matches!(r, ListRow::Pr(i) if app.pr(*i).unwrap().key.ends_with(&format!("#{n}")));
        app.rows.iter().position(k).unwrap()
    }

    fn header(app: &App, id: GroupId) -> usize {
        app.rows.iter().position(|r| matches!(r, ListRow::Header(h) if h.id == id)).unwrap()
    }

    /// The list's lines from its offset, the marker after the target's header, only while there is room.
    #[test]
    fn lines_on_screen_from_the_offset() {
        assert_eq!(visible_lines(10, 3, 4, None, |_| false), [Row(3), Row(4), Row(5), Row(6)]);
        assert_eq!(visible_lines(10, 3, 4, Some(4), |_| false), [Row(3), Row(4), Marker, Row(5)]);
        assert_eq!(visible_lines(10, 3, 4, Some(6), |_| false), [Row(3), Row(4), Row(5), Row(6)], "no room");
        assert_eq!(visible_lines(10, 3, 4, Some(1), |_| false), [Row(3), Row(4), Row(5), Row(6)], "scrolled off");
        assert_eq!(visible_lines(5, 3, 4, Some(4), |_| false), [Row(3), Row(4), Marker]);
        assert_eq!(visible_lines(0, 0, 4, None, |_| false), []);
        // A blank line before rows 2 and 5 (headers), never at the top.
        let gap = |r: usize| r == 2 || r == 5;
        assert_eq!(visible_lines(10, 0, 5, None, gap), [Row(0), Row(1), Gap, Row(2), Row(3)]);
        assert_eq!(visible_lines(10, 2, 5, None, gap), [Row(2), Row(3), Row(4), Gap, Row(5)], "not at the top");
        assert_eq!(visible_lines(10, 2, 4, None, gap), [Row(2), Row(3), Row(4), Gap]);
        assert_eq!(visible_lines(10, 1, 5, Some(2), gap), [Row(1), Gap, Row(2), Marker, Row(3)]);
    }

    /// A screen row is what was drawn there: in the area only, from its top; a row as what it showed, a PR's key or a
    /// header's group.
    #[test]
    fn a_screen_row_is_its_line() {
        let mut app = app();
        app.handle_key(key('v'));
        let (none, r504) = (header(&app, GroupId::NoLane), row_of(&app, "504"));
        let lines = app.list_hits(&visible_lines(app.rows.len(), none, 3, Some(none), |r| app.gap_before(r)));
        let state = MouseState { list: Some((Rect::new(1, 3, 40, 3), lines)), ..MouseState::default() };
        assert_eq!(state.list_line(1, 2), None, "above");
        assert_eq!(state.list_line(1, 3), Some(&Hit::Header(GroupId::NoLane)));
        assert_eq!(state.list_line(10, 4), Some(&Hit::Marker(None)));
        assert_eq!(r504, none + 1);
        assert_eq!(state.list_line(40, 5), Some(&Hit::Pr("github.com/acme/api#504".into(), GroupId::NoLane)));
        assert_eq!(state.list_line(41, 5), None, "right of it");
        assert_eq!(state.list_line(1, 6), None, "below");
    }

    /// A lane's header or row, a held lane's, NO LANE's: there; ON HOLD's header and a PR held on its own: refused;
    /// its own lane, the repository view: nowhere.
    #[test]
    fn where_a_dragged_pr_goes() {
        let mut app = app();
        app.handle_key(key('v'));
        let at = |app: &App, row: usize, key: &str| app.drop_target(app.group_of_row(row).unwrap(), key);
        let k813 = "github.com/acme/widgets#813";
        let k504 = "github.com/acme/api#504";
        let audit = Some(DropTarget::Lane("Audit log".into()));
        assert_eq!(at(&app, header(&app, GroupId::Lane("Audit log".into())), k813), audit);
        assert_eq!(at(&app, row_of(&app, "512"), k813), audit, "a lane's row");
        assert_eq!(at(&app, header(&app, GroupId::Lane("Proxy".into())), k813), Some(DropTarget::Lane("Proxy".into())));
        assert_eq!(at(&app, header(&app, GroupId::NoLane), k813), Some(DropTarget::NoLane));
        assert_eq!(at(&app, row_of(&app, "504"), k813), Some(DropTarget::NoLane), "NO LANE's row");
        let docs = Some(DropTarget::Lane("Docs".into()));
        assert_eq!(at(&app, header(&app, GroupId::HeldLane("Docs".into())), k813), docs);
        assert_eq!(at(&app, row_of(&app, "142"), k813), docs, "a held lane's row");
        assert_eq!(at(&app, header(&app, GroupId::OnHold), k813), Some(DropTarget::Refused));
        assert_eq!(at(&app, row_of(&app, "91"), k813), Some(DropTarget::Refused), "held on its own");
        // Its own lane: nowhere.
        assert_eq!(at(&app, header(&app, GroupId::Lane("Widget export".into())), k813), None);
        assert_eq!(at(&app, row_of(&app, "823"), k813), None);
        assert_eq!(at(&app, header(&app, GroupId::NoLane), k504), None);
        app.handle_key(key('v'));
        assert_eq!(at(&app, row_of(&app, "504"), k813), None, "by repository");
    }

    /// The capture: in the lane view, not by repository, nor in another view; `:mouse off` everywhere until `:mouse
    /// on`; `dash.mouse: false` from the start.
    #[test]
    fn capture_follows_the_view_and_the_setting() {
        let mut app = app();
        assert!(!app.mouse_capture(), "by repository: the terminal selects text");
        app.handle_key(key('v'));
        assert!(app.mouse_capture());
        app.view = View::Jobs;
        assert!(!app.mouse_capture());
        app.view = View::Dashboard;
        for (cmd, on) in [("mouse off", false), ("mouse on", true), ("mouse-off", false), ("mouse_on", true)] {
            app.handle_key(key(':'));
            for c in cmd.chars() {
                app.handle_key(key(c));
            }
            app.handle_key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
            assert_eq!(app.mouse_capture(), on, "{cmd}");
            assert_eq!(app.mouse.off, !on);
        }
        app.set_mouse(false);
        app.handle_key(key('v'));
        app.handle_key(key('v'));
        assert!(!app.mouse_capture(), "off: in the lane view too");
        app.set_mouse(true);
        app.handle_key(key('v'));
        assert!(!app.mouse_capture(), "on, by repository: off");
        let config = Config { mouse: false, ..Config::default() };
        let mut off = App::new(config, app.theme.clone(), Keymap::default());
        off.handle_key(key('v'));
        assert!(!off.mouse_capture(), "dash.mouse: false");
    }

    /// `:mouse off` and `:mouse on` from the Jobs view, a log and the inbox too (their keys are theirs, not these): the
    /// lane view, back, captures or not as they said.
    #[test]
    fn mouse_on_and_off_from_every_view() {
        let mut app = app();
        let palette = |app: &mut App, cmd: &str| {
            app.handle_key(key(':'));
            cmd.chars().for_each(|c| app.handle_key(key(c)));
            app.handle_key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
        };
        app.handle_key(key('v'));
        for (view, cmd, on) in
            [(View::Jobs, "mouse off", false), (View::Inbox, "mouse on", true), (View::Log, "mouse off", false)]
        {
            app.view = view;
            app.log = (view == View::Log).then(|| crate::jobs_app::LogView { id: "j1".into(), ..Default::default() });
            palette(&mut app, cmd);
            assert_eq!((app.view, app.mouse.off), (view, !on), "{view:?}");
            assert!(!app.mouse_capture(), "{view:?}: the terminal's there");
            app.view = View::Dashboard;
            assert_eq!(app.mouse_capture(), on, "{view:?}, then the lane view");
        }
    }

    /// A click on the list focuses the list, in any layout: the detail focused wide, then the terminal narrowed, a
    /// click on a row does not open the detail full screen.
    #[test]
    fn a_click_focuses_its_pane_after_a_resize() {
        let mut app = app();
        app.handle_key(key('v'));
        let r813 = row_of(&app, "813");
        let shown = visible_lines(app.rows.len(), 0, 20, None, |r| app.gap_before(r));
        let y = |row: usize| 3 + line_of(&shown, row);
        let lines = app.list_hits(&shown);
        app.size = (160, 45);
        app.mouse.list = Some((Rect::new(1, 3, 78, 20), lines.clone()));
        app.mouse.detail = Some(Rect::new(82, 3, 76, 30));
        let click = |app: &mut App, x, y| {
            app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y));
            app.handle_mouse(mouse(MouseEventKind::Up(MouseButton::Left), x, y));
        };
        click(&mut app, 5, y(r813));
        click(&mut app, 90, 10);
        assert_eq!(app.focus, Focus::Detail);
        app.size = (80, 24);
        app.mouse.list = Some((Rect::new(1, 3, 78, 18), lines));
        app.mouse.detail = None;
        click(&mut app, 5, y(r813 + 1));
        assert_eq!((app.focus, app.fullscreen), (Focus::List, false));
        assert_eq!(app.selected_row(), Some(r813 + 1));
    }

    /// A release on a blank line drops nothing, though the last move there showed a target: a refresh drew a gap
    /// where Proxy's header was. The same release on the header (the control) drops on Proxy.
    #[test]
    fn a_release_on_a_blank_line_drops_nothing() {
        for blank in [false, true] {
            let mut app = app();
            app.handle_key(key('v'));
            app.config_path = Some("/nonexistent/config.json".into());
            let area = Rect::new(1, 3, 78, 30);
            let shown = visible_lines(app.rows.len(), 0, 30, None, |r| app.gap_before(r));
            app.mouse.list = Some((area, app.list_hits(&shown)));
            let y = |row: usize| 3 + line_of(&shown, row);
            let (r813, proxy) = (row_of(&app, "813"), header(&app, GroupId::Lane("Proxy".into())));
            app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(r813)));
            app.handle_mouse(mouse(MouseEventKind::Drag(MouseButton::Left), 5, y(proxy)));
            assert_eq!(app.mouse.drag.as_ref().unwrap().target, Some(DropTarget::Lane("Proxy".into())));
            if blank {
                let mut hits = app.list_hits(&shown);
                hits[usize::from(y(proxy) - 3)] = Hit::Blank;
                app.mouse.list = Some((area, hits));
                app.mouse.forget_target_on_blank();
                assert_eq!(app.mouse.drag.as_ref().unwrap().target, None, "no hint of a move");
            }
            app.handle_mouse(mouse(MouseEventKind::Up(MouseButton::Left), 5, y(proxy)));
            assert!(app.mouse.drag.is_none());
            assert_eq!(app.effects.is_empty(), blank, "blank: {blank}");
        }
    }

    /// Presses, drags and the wheel on the list as drawn: a click selects; a drag marks its target; esc cancels; the
    /// repository view takes no mouse.
    #[test]
    fn clicks_drags_and_the_wheel() {
        let mut app = app();
        app.handle_key(key('v'));
        app.config_path = Some("/nonexistent/config.json".into());
        let len = app.rows.len();
        let area = Rect::new(1, 3, 78, 30);
        let shown = visible_lines(len, 0, 30, None, |r| app.gap_before(r));
        app.mouse.list = Some((area, app.list_hits(&shown)));
        let y = |row: usize| 3 + line_of(&shown, row);
        let r813 = row_of(&app, "813");
        app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(r813)));
        app.handle_mouse(mouse(MouseEventKind::Up(MouseButton::Left), 5, y(r813)));
        assert_eq!(app.selected.as_deref(), Some("github.com/acme/widgets#813"));
        assert!(app.mouse.drag.is_none() && app.effects.is_empty(), "a click moves nothing");
        // A header the cursor stops on: selected; NO LANE's (not folded): not.
        app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(header(&app, GroupId::NoLane))));
        assert_eq!(app.selected.as_deref(), Some("github.com/acme/widgets#813"));
        let proxy = header(&app, GroupId::Lane("Proxy".into()));
        app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(proxy)));
        assert_eq!(app.selected_group, Some(GroupId::Lane("Proxy".into())));
        // A header is not dragged.
        app.handle_mouse(mouse(MouseEventKind::Drag(MouseButton::Left), 5, y(proxy + 1)));
        assert!(app.mouse.drag.is_none());
        app.handle_mouse(mouse(MouseEventKind::Up(MouseButton::Left), 5, y(proxy + 1)));
        // A PR: its target follows, then esc cancels.
        app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(r813)));
        app.handle_mouse(mouse(MouseEventKind::Drag(MouseButton::Left), 5, y(r813)));
        assert!(app.mouse.drag.is_none(), "not off its line yet");
        app.handle_mouse(mouse(MouseEventKind::Drag(MouseButton::Left), 5, y(proxy)));
        assert_eq!(app.mouse.drag.as_ref().unwrap().target, Some(DropTarget::Lane("Proxy".into())));
        assert_eq!(app.drag_marker_row(), Some(proxy));
        app.handle_mouse(mouse(MouseEventKind::Drag(MouseButton::Left), 79, y(proxy)));
        assert_eq!(app.mouse.drag.as_ref().unwrap().target, None, "off the list");
        app.handle_key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE));
        assert!(app.mouse.drag.is_none());
        assert_eq!(app.selected.as_deref(), Some("github.com/acme/widgets#813"), "esc taken by the drag");
        app.handle_mouse(mouse(MouseEventKind::Up(MouseButton::Left), 5, y(proxy)));
        assert!(app.effects.is_empty());
        // The wheel moves the cursor.
        app.handle_mouse(mouse(MouseEventKind::ScrollDown, 5, y(0)));
        assert_eq!(app.selected_row(), Some(r813 + 1));
        app.handle_mouse(mouse(MouseEventKind::ScrollUp, 5, y(0)));
        assert_eq!(app.selected_row(), Some(r813));
        // By repository: nothing.
        app.handle_key(key('v'));
        let before = app.selected_row();
        app.handle_mouse(mouse(MouseEventKind::ScrollDown, 5, y(0)));
        app.handle_mouse(mouse(MouseEventKind::Down(MouseButton::Left), 5, y(0)));
        assert_eq!(app.selected_row(), before);
    }
}
