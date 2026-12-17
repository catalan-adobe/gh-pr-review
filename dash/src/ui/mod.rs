//! Drawing. `draw` paints the whole screen from the app state and never waits on anything.

pub mod detail;
pub mod help;
pub mod inbox;
pub mod jobs;
pub mod list;
pub mod markdown;
pub mod palette;
pub mod sparkline;

use crate::app::{App, Freshness, LayoutMode, Mode, ShowState, View};
use crate::grouping::Grouping;
use crate::keys::{Action, Focus};
use crate::model::{Stage, age, parse_time};
use crate::mouse_app::DropTarget;
use crate::run_model::ModelSource;
use crate::theme::Theme;
use ratatui::Frame;
use ratatui::buffer::Buffer;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Paragraph, Wrap};
use unicode_width::UnicodeWidthStr;

/// Box-drawing characters, or ASCII ones with `--ascii`.
pub struct Lines {
    pub h: &'static str,
    pub v: &'static str,
    pub tl: &'static str,
    pub tr: &'static str,
    pub bl: &'static str,
    pub br: &'static str,
    /// ├ ┤ ┬ ┴
    pub left_t: &'static str,
    pub right_t: &'static str,
    pub top_t: &'static str,
    pub bottom_t: &'static str,
}

impl Lines {
    /// The border set for a popup block.
    pub fn border_set(&self) -> ratatui::symbols::border::Set<'static> {
        ratatui::symbols::border::Set {
            top_left: self.tl,
            top_right: self.tr,
            bottom_left: self.bl,
            bottom_right: self.br,
            vertical_left: self.v,
            vertical_right: self.v,
            horizontal_top: self.h,
            horizontal_bottom: self.h,
        }
    }

    pub fn for_theme(theme: &Theme) -> Lines {
        if theme.ascii {
            Lines {
                h: "-",
                v: "|",
                tl: "+",
                tr: "+",
                bl: "+",
                br: "+",
                left_t: "+",
                right_t: "+",
                top_t: "+",
                bottom_t: "+",
            }
        } else {
            Lines {
                h: "─",
                v: "│",
                tl: "╭",
                tr: "╮",
                bl: "╰",
                br: "╯",
                left_t: "├",
                right_t: "┤",
                top_t: "┬",
                bottom_t: "┴",
            }
        }
    }
}

/// Display width of a string.
pub fn width(s: &str) -> usize {
    UnicodeWidthStr::width(s)
}

/// Cuts `s` to `max` columns, ending with `ell` when cut.
pub fn truncate(s: &str, max: usize, ell: &str) -> String {
    if width(s) <= max {
        return s.to_string();
    }
    let room = max.saturating_sub(width(ell));
    let mut out = String::new();
    let mut w = 0;
    for c in s.chars() {
        let cw = unicode_width::UnicodeWidthChar::width(c).unwrap_or(0);
        if w + cw > room {
            break;
        }
        out.push(c);
        w += cw;
    }
    if max >= width(ell) {
        out.push_str(ell);
    }
    out
}

/// Pads (or cuts) `s` to exactly `w` columns.
pub fn pad(s: &str, w: usize, ell: &str) -> String {
    let t = truncate(s, w, ell);
    let fill = w.saturating_sub(width(&t));
    format!("{t}{}", " ".repeat(fill))
}

fn put(buf: &mut Buffer, x: u16, y: u16, sym: &str, style: Style) {
    if let Some(cell) = buf.cell_mut((x, y)) {
        cell.set_symbol(sym).set_style(style);
    }
}

fn hline(buf: &mut Buffer, outer: Rect, y: u16, lines: &Lines, style: Style) {
    for x in outer.x + 1..outer.right() - 1 {
        put(buf, x, y, lines.h, style);
    }
    put(buf, outer.x, y, lines.left_t, style);
    put(buf, outer.right() - 1, y, lines.right_t, style);
}

fn vline(buf: &mut Buffer, x: u16, top: u16, bottom: u16, lines: &Lines, style: Style) {
    for y in top + 1..bottom {
        put(buf, x, y, lines.v, style);
    }
    put(buf, x, top, lines.top_t, style);
    put(buf, x, bottom, lines.bottom_t, style);
}

fn frame_box(buf: &mut Buffer, r: Rect, lines: &Lines, style: Style) {
    if r.width < 2 || r.height < 2 {
        return;
    }
    let (l, t, rt, b) = (r.x, r.y, r.right() - 1, r.bottom() - 1);
    for x in l + 1..rt {
        put(buf, x, t, lines.h, style);
        put(buf, x, b, lines.h, style);
    }
    for y in t + 1..b {
        put(buf, l, y, lines.v, style);
        put(buf, rt, y, lines.v, style);
    }
    put(buf, l, t, lines.tl, style);
    put(buf, rt, t, lines.tr, style);
    put(buf, l, b, lines.bl, style);
    put(buf, rt, b, lines.br, style);
}

/// Removes every color (`NO_COLOR`); bold, dim and underline stay.
pub fn strip_colors(buf: &mut Buffer) {
    let area = buf.area;
    for y in area.top()..area.bottom() {
        for x in area.left()..area.right() {
            if let Some(cell) = buf.cell_mut((x, y)) {
                cell.fg = Color::Reset;
                cell.bg = Color::Reset;
            }
        }
    }
}

pub fn draw(frame: &mut Frame, app: &mut App) {
    let area = frame.area();
    app.size = (area.width, area.height);
    // Where the list and the detail are drawn, for the mouse: drawn again below.
    app.mouse.list = None;
    app.mouse.detail = None;
    app.mouse.toast = None;
    let theme = app.theme.clone();
    let lines = Lines::for_theme(&theme);
    let border = theme.muted();

    if area.width < 20 || area.height < 6 {
        frame.render_widget(Paragraph::new("Terminal too small"), area);
        return;
    }

    let inner = Rect::new(area.x + 1, area.y + 1, area.width - 2, area.height - 2);
    // A long error wraps over up to three lines.
    let message = message_line(app).map(|m| Paragraph::new(m).wrap(Wrap { trim: false }));
    let msg_height = message.as_ref().map_or(0, |p| p.line_count(inner.width - 1).clamp(1, 3) as u16);
    let [counts, sep1, body, msg, sep2, footer] = Layout::vertical([
        Constraint::Length(1),
        Constraint::Length(1),
        Constraint::Min(1),
        Constraint::Length(msg_height),
        Constraint::Length(1),
        Constraint::Length(1),
    ])
    .areas(inner);

    frame_box(frame.buffer_mut(), area, &lines, border);
    hline(frame.buffer_mut(), area, sep1.y, &lines, border);
    hline(frame.buffer_mut(), area, sep2.y, &lines, border);
    render_title(frame, app, area);
    render_counts(frame, app, counts);
    if let Some(m) = message {
        frame.render_widget(m, Rect { x: msg.x + 1, width: msg.width.saturating_sub(1), ..msg });
    }

    // The inbox splits as the dashboard does: its drafts for the list, the selected one's text for the detail.
    let inbox = app.view == View::Inbox;
    let render_list = |frame: &mut Frame, app: &mut App, r: Rect| {
        if inbox { inbox::render_list(frame, app, r) } else { list::render(frame, app, r) }
    };
    let render_detail = |frame: &mut Frame, app: &mut App, r: Rect| {
        if inbox {
            inbox::render_text(frame, app, r)
        } else {
            app.mouse.detail = Some(r);
            detail::render(frame, app, r)
        }
    };
    match (app.view, app.layout()) {
        (View::Jobs, _) => jobs::render_jobs(frame, app, body),
        (View::Log, _) => jobs::render_log(frame, app, body),
        (View::Inbox, LayoutMode::Narrow) => {
            if app.inbox.on_text() {
                let text_area = Rect::new(body.x + 1, body.y, body.width.saturating_sub(1), body.height);
                inbox::render_text(frame, app, text_area);
            } else {
                inbox::render_list(frame, app, body);
            }
        }
        (_, LayoutMode::Wide) => {
            let list_w = (body.width / 2).max(40);
            let list_area = Rect::new(body.x, body.y, list_w, body.height);
            let detail_area =
                Rect::new(body.x + list_w + 2, body.y, body.width.saturating_sub(list_w + 2), body.height);
            if msg_height == 0 {
                vline(frame.buffer_mut(), body.x + list_w, sep1.y, sep2.y, &lines, border);
            } else {
                // The message line is the whole width: the divider stops above it.
                let x = body.x + list_w;
                put(frame.buffer_mut(), x, sep1.y, lines.top_t, border);
                for y in sep1.y + 1..msg.y {
                    put(frame.buffer_mut(), x, y, lines.v, border);
                }
            }
            render_list(frame, app, list_area);
            render_detail(frame, app, detail_area);
        }
        (_, LayoutMode::Stacked) => {
            let mut list_h = (body.height * 45 / 100).max(6).min(body.height.saturating_sub(4));
            if inbox {
                // As tall as the drafts need (a heading, an error line), the rest for the text.
                let need = app.inbox.count() as u16 + 1 + u16::from(app.inbox.error.is_some());
                list_h = list_h.min(need.max(4));
            }
            let list_area = Rect::new(body.x, body.y, body.width, list_h);
            let sep_y = body.y + list_h;
            hline(frame.buffer_mut(), area, sep_y, &lines, border);
            let detail_area = Rect::new(body.x + 1, sep_y + 1, body.width.saturating_sub(1), body.bottom() - sep_y - 1);
            render_list(frame, app, list_area);
            render_detail(frame, app, detail_area);
        }
        (_, LayoutMode::Narrow) => {
            if app.fullscreen {
                let detail_area = Rect::new(body.x + 1, body.y, body.width.saturating_sub(1), body.height);
                app.mouse.detail = Some(detail_area);
                detail::render(frame, app, detail_area);
            } else {
                list::render(frame, app, body);
            }
        }
    }

    // The gc count on the right: on the dashboard 100 columns wide or more, room is kept for it (the keys get the
    // rest); elsewhere it shows when the keys leave room.
    let gc = gc_line(app);
    let keep = match &gc {
        Some(gc) if app.view == View::Dashboard && footer.width >= 100 => gc.width() as u16 + 2,
        _ => 0,
    };
    let hints = footer_line(app, footer.width.saturating_sub(keep) as usize);
    let hints_width = hints.width() as u16;
    frame.render_widget(Paragraph::new(hints), footer);
    if let Some(gc) = gc {
        let w = gc.width() as u16;
        if keep > 0 || hints_width + w + 2 <= footer.width {
            frame.render_widget(Paragraph::new(gc), Rect::new(footer.right() - w, footer.y, w, 1));
        }
    }

    // Above the footer's separator, over the body's bottom right.
    // Over the list or the detail: the mouse finds nothing there.
    app.mouse.toast = jobs::render_toasts(frame, app, Rect::new(inner.x, body.y, inner.width, sep2.y - body.y));
    match app.mode {
        Mode::Help => help::render(frame, app, area),
        Mode::Palette => palette::render(frame, app, area),
        Mode::Unmute => palette::render_unmute(frame, app, area),
        Mode::MuteStale => palette::render_mute_stale(frame, app, area),
        Mode::LanePick => palette::render_lane_pick(frame, app, area),
        Mode::Lanes => palette::render_lanes(frame, app, area),
        _ => {}
    }
    jobs::render_dialog(frame, app, area);
    // Over the `r`/`p` dialog when it was opened there.
    if app.mode == Mode::Model {
        palette::render_model(frame, app, area);
    }
    if app.mode == Mode::Reject {
        inbox::render_reject(frame, app, area);
    }
    if app.mode == Mode::Hold {
        palette::render_hold(frame, app, area);
    }

    if !theme.color {
        strip_colors(frame.buffer_mut());
    }
}

fn render_title(frame: &mut Frame, app: &App, area: Rect) {
    let t = &app.theme;
    let title =
        Line::from(vec![Span::raw(" "), Span::styled("gh pr-review", t.accent().patch(t.bold())), Span::raw(" ")]);
    frame.buffer_mut().set_line(area.x + 2, area.y, &title, area.width.saturating_sub(4));

    let mut right: Vec<Span> = Vec::new();
    let dot = format!(" {} ", t.dot());
    let jobs = jobs::counts_text(app);
    let has_jobs = jobs.is_some();
    // Narrow, the running jobs come first: the accounts and the time are cut before them.
    let jobs_first = area.width < 100;
    if let Some(jobs) = jobs.clone().filter(|_| jobs_first) {
        right.push(Span::styled(jobs, t.accent()));
        right.push(Span::raw(dot.clone()));
    }
    if let Some(status) = &app.status {
        let n = status.accounts.len();
        if n > 0 {
            right.push(Span::raw(format!("{n} account{}", if n == 1 { "" } else { "s" })));
            let failed: Vec<String> = status
                .accounts
                .iter()
                .filter(|a| !a.ok)
                .map(|a| match &a.user {
                    Some(u) => format!("{u}@{}", a.host),
                    None => a.host.clone(),
                })
                .collect();
            if !failed.is_empty() {
                right.push(Span::raw(" ("));
                right.push(Span::styled(format!("{} {}", t.cross(), failed.join(", ")), t.bad()));
                right.push(Span::raw(")"));
            }
            right.push(Span::raw(dot.clone()));
        }
        if let Some(at) = status.generated_at.as_deref().and_then(parse_time) {
            let ago = age(app.now - at);
            let text = if ago == "now" { "refreshed just now".to_string() } else { format!("refreshed {ago} ago") };
            right.push(Span::raw(text));
        }
    }
    if let Some(jobs) = jobs.filter(|_| !jobs_first) {
        if !right.is_empty() {
            right.push(Span::raw(dot.clone()));
        }
        right.push(Span::styled(jobs, t.accent()));
    }
    if app.refreshing {
        if !right.is_empty() {
            right.push(Span::raw(dot.clone()));
        }
        right.push(Span::styled(format!("{} refreshing", t.spinner()), t.accent()));
    }
    if let Some(note) = &app.source_note {
        if !right.is_empty() {
            right.push(Span::raw(dot.clone()));
        }
        right.push(Span::styled(note.clone(), t.warn()));
    }
    // The rounds' model, first: the first thing left out when the rest needs the room, and never in a narrow header
    // (below 100 columns, where the jobs come first), however short the rest is.
    let model = match app.effective_model() {
        _ if jobs_first => None,
        (Some(m), source) => Some((m, if source == ModelSource::Dashboard { t.accent() } else { Style::new() })),
        (None, source) if matches!(app.cli_model, Some(Err(_))) => Some((source.title().to_string(), t.muted())),
        (None, _) => None,
    };
    let min_x = area.x + 2 + 16;
    let room = area.right().saturating_sub(2).saturating_sub(min_x) as usize;
    // The shepherd's drafts waiting, when there are: left out when the line is short, after the model (below 100
    // columns, after the jobs).
    let drafts = app.inbox.count();
    if drafts > 0 {
        let at = if jobs_first && has_jobs { 2 } else { 0 };
        let mut spans = vec![Span::styled(
            format!("{} {drafts} draft{}", t.sym("✎", "%"), if drafts == 1 { "" } else { "s" }),
            t.accent(),
        )];
        if right.len() > at {
            spans.push(Span::raw(dot.clone()));
        }
        if Line::from(right.clone()).width() + 2 + Line::from(spans.clone()).width() <= room {
            right.splice(at..at, spans);
        }
    }
    if let Some((m, style)) = model {
        let rest = Line::from(right.clone()).width() + 2;
        let mut spans = vec![Span::styled("model ", t.muted()), Span::styled(m, style)];
        if !right.is_empty() {
            spans.push(Span::raw(dot.clone()));
        }
        if rest + Line::from(spans.clone()).width() <= room {
            right.splice(0..0, spans);
        }
    }
    if right.is_empty() {
        return;
    }
    right.insert(0, Span::raw(" "));
    right.push(Span::raw(" "));
    let line = Line::from(right);
    let w = line.width() as u16;
    let x = (area.right().saturating_sub(2 + w)).max(min_x);
    frame.buffer_mut().set_line(x, area.y, &line, area.right().saturating_sub(x + 2));
}

fn render_counts(frame: &mut Frame, app: &App, area: Rect) {
    let t = &app.theme;
    let mut spans = vec![Span::raw(" ")];
    // Over every PR listed (the filter's), folded or not: a held PR counts as HOLD only.
    if app.status.is_some() {
        let c = app.counts;
        let stages = Stage::ALL.map(|s| (s.name(), c.stage(s), t.stage(s)));
        for (name, n, style) in stages.into_iter().chain([("HOLD", c.hold, Style::new())]) {
            let style = if n == 0 { t.muted() } else { style };
            spans.push(Span::styled(format!("{name} "), style));
            spans.push(Span::styled(n.to_string(), style.patch(t.bold())));
            spans.push(Span::raw("   "));
        }
    }
    let left = Line::from(spans);
    // The counts' width, their trailing spaces left out.
    let counts_w = left.width() - left.spans.last().map_or(0, |s| s.content.len() - s.content.trim_end().len());
    frame.render_widget(Paragraph::new(left), area);

    let filter_hint = app.keymap.hint(Action::Filter, t.ascii).unwrap_or_else(|| "/".into());
    // The view (`v`), then the filter, three columns after the counts. Short of room, the view goes first, then the
    // query keeps its end (where it is typed).
    let room = (area.width as usize).saturating_sub(counts_w + 3);
    let view = match app.grouping {
        Grouping::Repository => Span::styled(app.grouping.title(), t.muted()),
        Grouping::Lane => Span::styled(app.grouping.title(), t.accent()),
    };
    let (before, after) = match app.mode {
        Mode::Filter => (format!("{filter_hint} "), vec![Span::styled(t.sym("▏", "_"), t.accent()), Span::raw(" ")]),
        _ if !app.filter.is_empty() => (format!("{filter_hint} "), vec![Span::styled("  esc clears ", t.muted())]),
        _ => (format!("{filter_hint} filter "), Vec::new()),
    };
    let filtering = app.mode == Mode::Filter || !app.filter.is_empty();
    let query = if filtering { app.filter.as_str() } else { "" };
    let fixed = width(&before) + after.iter().map(Span::width).sum::<usize>();
    let full = width(view.content.as_ref()) + 3 + fixed + width(query);
    let mut spans = Vec::new();
    if full <= room {
        spans.extend([view, Span::raw("   ")]);
    }
    if fixed > room {
        return;
    }
    let query = if full <= room { query.to_string() } else { palette::tail(query, room - fixed, t.ellipsis()) };
    spans.push(Span::styled(before, if filtering { t.accent() } else { t.muted() }));
    if !query.is_empty() {
        spans.push(Span::styled(query, t.bold()));
    }
    spans.extend(after);
    let right = Line::from(spans);
    let w = right.width() as u16;
    let r = Rect::new(area.right() - w, area.y, w, 1);
    frame.render_widget(Paragraph::new(right), r);
}

/// The error or info line above the footer.
fn message_line(app: &App) -> Option<Line<'static>> {
    let t = &app.theme;
    if let Some(e) = &app.status_error {
        let prefix = if app.status.is_some() { "refresh failed, showing older data: " } else { "" };
        return Some(Line::from(vec![
            Span::styled(format!("{} ", t.cross()), t.bad().patch(t.bold())),
            Span::styled(format!("{prefix}{e}"), t.bad()),
        ]));
    }
    if let Some(m) = app.message.as_ref() {
        let style = if m.error { t.bad() } else { t.accent() };
        return Some(Line::from(Span::styled(m.text.clone(), style)));
    }
    // The detail on screen is from before the last refresh: reading it again failed.
    if app.detail_visible()
        && let Some(ShowState::Loaded(_, Freshness::Stale(e))) = app.selected_show()
    {
        let pr = app.selected_pr().map(|p| p.pr_ref().short()).unwrap_or_default();
        return Some(Line::from(vec![
            Span::styled(format!("{} ", t.cross()), t.bad().patch(t.bold())),
            Span::styled(format!("{pr}: the detail could not be read again, it is the last one read: {e}"), t.bad()),
        ]));
    }
    None
}

/// The review worktrees `gh pr-review gc` would clean up (`gc_candidates`): a number, `?` when status could not tell
/// (`null`: unknown, never 0), nothing when there are none.
fn gc_line(app: &App) -> Option<Line<'static>> {
    let t = &app.theme;
    let status = app.status.as_ref()?;
    let (n, plural) = match status.gc_candidates {
        Some(0) => return None,
        Some(n) => (n.to_string(), n != 1),
        None => ("?".to_string(), true),
    };
    Some(Line::from(vec![
        Span::styled("gc: ", t.muted()),
        Span::styled(n, t.warn()),
        Span::styled(format!(" worktree{} ", if plural { "s" } else { "" }), t.muted()),
    ]))
}

/// The keys that apply now, as many as fit in `room` columns: the first ones matter most.
fn footer_line(app: &App, room: usize) -> Line<'static> {
    let t = &app.theme;
    let km = &app.keymap;
    let a = t.ascii;
    let hint = |action: Action| km.hint(action, a);
    let pair = |x: Action, y: Action| match (hint(x), hint(y)) {
        (Some(x), Some(y)) => Some(format!("{x}/{y}")),
        (x, y) => x.or(y),
    };
    let up_down = if a { "up/down" } else { "↑/↓" };
    let enter = if a { "enter" } else { "⏎" };
    // A drag: where releasing the button moves the PR.
    let drag = app.mouse.drag.as_ref().filter(|_| app.mouse_capture());
    let drop = drag.map(|d| {
        let pr = crate::model::PrRef::parse(&d.key).short();
        match &d.target {
            Some(DropTarget::Lane(lane)) => format!("move {pr} to {lane}"),
            Some(DropTarget::NoLane) => format!("take {pr} out of its lane"),
            _ => format!("{pr} on a lane or NO LANE"),
        }
    });
    let items: Vec<(Option<String>, &str)> = match app.mode {
        Mode::Reject => vec![
            (Some("type".into()), "the reason"),
            (Some(enter.into()), "reject (empty: no reason)"),
            (Some("esc".into()), "cancel"),
        ],
        Mode::Hold => vec![
            (Some("type".into()), "a note"),
            (Some(enter.into()), "put on hold (empty: no note)"),
            (Some("esc".into()), "cancel"),
        ],
        Mode::LanePick if app.lane_pick.as_ref().is_some_and(|p| p.naming.is_some()) => vec![
            (Some("type".into()), "the name"),
            (Some(enter.into()), "make it and move the PR"),
            (Some("esc".into()), "back"),
        ],
        Mode::LanePick => vec![
            (Some("type".into()), "to match"),
            (Some(up_down.into()), "move"),
            (Some(enter.into()), "move the PR there"),
            (Some("esc".into()), "close"),
        ],
        Mode::Lanes => match app.lanes_edit.as_ref().and_then(|e| e.input.as_ref()) {
            Some(crate::lanes_app::LanesInput::Delete { .. }) => {
                vec![(Some("y".into()), "delete"), (Some("n".into()), "keep it"), (Some("esc".into()), "keep it")]
            }
            Some(_) => {
                vec![(Some("type".into()), "the name"), (Some(enter.into()), "save"), (Some("esc".into()), "cancel")]
            }
            // Nothing to edit until the list is read.
            None if app.lanes_edit.as_ref().is_some_and(|e| e.reading.is_some()) => {
                vec![(Some("esc".into()), "close")]
            }
            // One edit at a time: the others wait for its answer (the list says "saving…"); none after a read back
            // that failed (the list says so).
            None if !app.organizing.is_empty() || app.lanes_edit.as_ref().is_some_and(|e| e.stale.is_some()) => {
                vec![(Some("j/k".into()), "move"), (Some("esc".into()), "close")]
            }
            None => vec![
                (Some("j/k".into()), "move"),
                (Some("r".into()), "rename"),
                (Some("d".into()), "delete"),
                (Some("K/J".into()), "move up/down"),
                (Some("n".into()), "new"),
                (Some("esc".into()), "close"),
            ],
        },
        Mode::Model => vec![
            (Some("type".into()), "<provider>/<model>"),
            (Some(enter.into()), "save (empty: the CLI's)"),
            (Some("esc".into()), "cancel"),
        ],
        _ if matches!(&app.dialog, Some(crate::jobs_app::Dialog::Launch(l)) if l.check.is_ok()) => vec![
            (Some(enter.into()), "choose"),
            (
                (app.dialog_view.rows > app.dialog_view.height).then(|| if a { "j/k" } else { "j/k ↓/↑" }.into()),
                "scroll",
            ),
            (Some("tab".into()), "move"),
            (Some("y".into()), "yes"),
            (app.dialog_model_key().map(|k| k.display(a)), "model"),
            (Some("esc".into()), "cancel"),
        ],
        _ if app.dialog.is_some() => vec![
            (Some(enter.into()), "choose"),
            (
                (app.dialog_view.rows > app.dialog_view.height).then(|| if a { "j/k" } else { "j/k ↓/↑" }.into()),
                "scroll",
            ),
            (Some("tab".into()), "move"),
            (Some("y".into()), "yes"),
            (Some("esc".into()), "cancel"),
        ],
        Mode::Normal if drop.is_some() => {
            vec![(Some("release".into()), drop.as_deref().unwrap_or_default()), (Some("esc".into()), "cancel")]
        }
        Mode::Normal if app.view == View::Log => vec![
            (pair(Action::MoveDown, Action::MoveUp), "scroll"),
            if app.can_open_preview() { (hint(Action::PostPreview), "read/post preview") } else { (None, "") },
            (hint(Action::FollowLog), "follow"),
            (hint(Action::Last), "end"),
            (hint(Action::StopJob), "stop"),
            (hint(Action::Back), "back"),
            (hint(Action::Help), "help"),
            (hint(Action::Quit), "quit"),
        ],
        Mode::Normal if app.view == View::Inbox => {
            let on_text = app.inbox.on_text();
            let narrow = app.layout() == LayoutMode::Narrow;
            let some = app.inbox.selected_draft().is_some();
            let mut v = vec![(pair(Action::MoveDown, Action::MoveUp), if on_text { "scroll" } else { "move" })];
            if !on_text && some {
                v.push((hint(Action::Open), if narrow { "read" } else { "text" }));
            }
            if some {
                v.extend([
                    (hint(Action::ApproveDraft), "approve"),
                    (hint(Action::EditDraft), "edit"),
                    (hint(Action::RejectDraft), "reject"),
                ]);
            }
            v.extend([
                (hint(Action::Back), "back"),
                (hint(Action::Help), "help"),
                (hint(Action::Quit), "quit"),
                (hint(Action::Jobs), "jobs"),
                (hint(Action::Refresh), "refresh"),
            ]);
            v
        }
        Mode::Normal if app.view == View::Jobs => vec![
            (pair(Action::MoveDown, Action::MoveUp), "move"),
            (hint(Action::Open), "log"),
            if app.can_open_preview() { (hint(Action::PostPreview), "read/post preview") } else { (None, "") },
            (hint(Action::StopJob), "stop"),
            (hint(Action::ClearJobs), "clear finished"),
            (hint(Action::Back), "back"),
            (hint(Action::Help), "help"),
            (hint(Action::Quit), "quit"),
        ],
        Mode::Filter => vec![
            (Some("type".into()), "to filter"),
            (Some(up_down.into()), "move"),
            (Some(enter.into()), "keep"),
            (Some("esc".into()), "clear"),
        ],
        Mode::Palette => vec![
            (Some("type".into()), "to search"),
            (Some(up_down.into()), "move"),
            (Some(enter.into()), "run"),
            (Some("esc".into()), "close"),
        ],
        Mode::Help => vec![(pair(Action::MoveDown, Action::MoveUp), "scroll"), (Some("esc".into()), "close")],
        Mode::MuteStale if app.mute_stale.as_ref().is_none_or(|l| l.rows.is_empty()) => {
            vec![(Some(enter.into()), "close"), (Some("esc".into()), "close")]
        }
        Mode::MuteStale => vec![
            (Some("j/k".into()), "move"),
            (Some("space".into()), "check"),
            (Some("a".into()), "check the group"),
            (Some(enter.into()), "mute the checked"),
            (Some("esc".into()), "cancel"),
        ],
        Mode::Unmute => vec![
            (Some(up_down.into()), "move"),
            (Some(enter.into()), "remove the entry"),
            (Some("esc".into()), "close"),
        ],
        Mode::Normal if app.focus == Focus::Detail && app.detail_visible() => {
            let in_rounds = app.tab == crate::app::Tab::Rounds && app.detail.round_view.is_none();
            let mut v = vec![
                (pair(Action::MoveDown, Action::MoveUp), if in_rounds { "round" } else { "scroll" }),
                (Some("1-5".into()), "tab"),
            ];
            if in_rounds {
                v.push((hint(Action::Open), "review"));
            } else if app.tab == crate::app::Tab::Threads {
                v.push((hint(Action::Open), "fold"));
            } else if app.tab == crate::app::Tab::Findings && app.finding_count() > 0 {
                v[0].1 = "finding";
                v.push((hint(Action::EditFinding), "edit"));
            } else if app.tab == crate::app::Tab::Shepherd && app.draft_in_view().is_some() {
                v.extend([
                    (hint(Action::ApproveDraft), "approve"),
                    (hint(Action::EditDraft), "edit"),
                    (hint(Action::RejectDraft), "reject"),
                ]);
            }
            v.extend([
                (hint(Action::Back), "back"),
                (hint(Action::FocusNext), "list"),
                (hint(Action::Help), "help"),
                (hint(Action::Quit), "quit"),
            ]);
            v
        }
        // The Shepherd tab on screen with a draft: its keys first.
        Mode::Normal if app.tab == crate::app::Tab::Shepherd && app.draft_in_view().is_some() => vec![
            (pair(Action::MoveDown, Action::MoveUp), "move"),
            (hint(Action::ApproveDraft), "approve"),
            (hint(Action::EditDraft), "edit"),
            (hint(Action::RejectDraft), "reject"),
            (hint(Action::Open), "open"),
            (hint(Action::Shepherd), "shepherd"),
            (hint(Action::Inbox), "inbox"),
            (hint(Action::Help), "help"),
            (hint(Action::Quit), "quit"),
        ],
        Mode::Normal => vec![
            (pair(Action::MoveDown, Action::MoveUp), "move"),
            (hint(Action::Open), "open"),
            (hint(Action::RunRound), "round"),
            (hint(Action::Preview), "preview"),
            (hint(Action::AskAgent), "agent"),
            (hint(Action::Jobs), "jobs"),
            (hint(Action::Help), "help"),
            (hint(Action::Quit), "quit"),
            (hint(Action::Inbox), "inbox"),
            (hint(Action::Worktree), "worktree"),
            (hint(Action::Delta), "delta"),
            (hint(Action::OpenBrowser), "browser"),
            (hint(Action::CopyUrl), "copy"),
            (hint(Action::Mute), "mute"),
            (hint(Action::Hold), "hold"),
            (hint(Action::MoveToLane), "lane"),
            (hint(Action::LaneView), "view"),
            (hint(Action::Fold), "fold"),
            (hint(Action::Info), "info"),
            (hint(Action::Shepherd), "shepherd"),
            (hint(Action::Filter), "filter"),
            (hint(Action::Palette), "palette"),
            (hint(Action::Refresh), "refresh"),
            (hint(Action::SetModel), "model"),
        ],
    };
    let mut spans = vec![Span::raw(" ")];
    let mut used = 1;
    for (k, label) in items {
        let Some(k) = k else { continue };
        let w = width(&k) + width(label) + 1;
        if used + w > room {
            break;
        }
        used += w + 2;
        spans.push(Span::styled(k, t.accent()));
        spans.push(Span::styled(format!(" {label}  "), t.muted()));
    }
    Line::from(spans)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncates_by_display_width() {
        assert_eq!(truncate("hello world", 8, "…"), "hello w…");
        assert_eq!(truncate("hello", 8, "…"), "hello");
        assert_eq!(pad("ab", 4, "…"), "ab  ");
        assert_eq!(truncate("日本語テキスト", 5, "…"), "日本…");
        assert_eq!(truncate("abc", 0, "…"), "");
    }
}
