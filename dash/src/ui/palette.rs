//! The `:` command palette: every action by name, fuzzy-matched; `:unmute`'s list of the ignore entries;
//! `:mute-stale`'s checklist of the stale PRs; and the one-line inputs of `m` (the rounds' model) and `H` (a hold's
//! note).

use super::{Lines, pad, width};
use crate::app::App;
use crate::model::PrRef;
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::Modifier;
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph};

pub fn render(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let items = app.palette_items();
    let w = area.width.saturating_sub(4).min(64);
    let max_rows = area.height.saturating_sub(8).max(3) as usize;
    let h = (items.len().min(max_rows) as u16 + 4).min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + 3.min(area.height.saturating_sub(h)), w, h);
    let inner_w = w.saturating_sub(4) as usize;

    let mut lines = vec![
        Line::from(vec![
            Span::styled(": ", t.accent().add_modifier(Modifier::BOLD)),
            Span::styled(app.palette_query.clone(), t.bold()),
            Span::styled(t.sym("▏", "_"), t.accent()),
        ]),
        Line::raw(""),
    ];
    if items.is_empty() {
        lines.push(Line::from(Span::styled("No action matches.", t.muted())));
    }
    let sel = app.palette_selected.min(items.len().saturating_sub(1));
    let visible = max_rows.min(h.saturating_sub(4) as usize);
    let offset = sel.saturating_sub(visible.saturating_sub(1));
    for (i, a) in items.iter().enumerate().skip(offset).take(visible) {
        let selected = i == sel;
        let key = app.keymap.hint(*a, t.ascii).unwrap_or_default();
        let title_w = inner_w.saturating_sub(width(&key) + 3);
        lines.push(Line::from(vec![
            if selected { Span::styled(t.bar(), t.accent()) } else { Span::raw(" ") },
            Span::raw(" "),
            Span::styled(pad(a.title(), title_w, t.ellipsis()), if selected { t.bold() } else { Default::default() }),
            Span::raw(" "),
            Span::styled(key, t.muted()),
        ]));
    }

    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(" Commands ", t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, popup);
    frame.render_widget(Paragraph::new(lines).block(block), popup);
}

/// `:unmute`: the config's ignore entries; enter removes the selected one.
pub fn render_unmute(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let items = &app.unmute_entries;
    let w = area.width.saturating_sub(4).min(64);
    let max_rows = area.height.saturating_sub(8).max(3) as usize;
    let h = (items.len().min(max_rows) as u16 + 4).min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + 3.min(area.height.saturating_sub(h)), w, h);
    let inner_w = w.saturating_sub(4) as usize;
    let mut lines = vec![
        Line::from(Span::styled(pad("Remove from the ignore list:", inner_w, t.ellipsis()), t.muted())),
        Line::raw(""),
    ];
    let sel = app.unmute_selected.min(items.len().saturating_sub(1));
    let visible = max_rows.min(h.saturating_sub(4) as usize);
    let offset = sel.saturating_sub(visible.saturating_sub(1));
    for (i, entry) in items.iter().enumerate().skip(offset).take(visible) {
        let selected = i == sel;
        lines.push(Line::from(vec![
            if selected { Span::styled(t.bar(), t.accent()) } else { Span::raw(" ") },
            Span::raw(" "),
            Span::styled(
                pad(entry, inner_w.saturating_sub(2), t.ellipsis()),
                if selected { t.bold() } else { Default::default() },
            ),
        ]));
    }
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(" Unmute ", t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, popup);
    frame.render_widget(Paragraph::new(lines).block(block), popup);
}

/// `m`: the one-line input for `dash.model`, with the pattern, the model the rounds run with now, and what the input
/// would do (in red when it is not a model).
pub fn render_model(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let w = area.width.saturating_sub(4).min(72);
    let h = 7.min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + 3.min(area.height.saturating_sub(h)), w, h);
    let inner_w = w.saturating_sub(4) as usize;
    // The end of the input shows when it is longer than the line.
    let input = &app.model_input;
    let room = inner_w.saturating_sub(3);
    let shown = tail(input, room, t.ellipsis());
    let (status, style) = match crate::run_model::input_model(input) {
        None => ("Empty: rounds use gh pr-review's default (dash.model removed)".to_string(), t.muted()),
        Some(Ok(m)) if app.config.model.as_deref() == Some(m.as_str()) => ("Unchanged".to_string(), t.muted()),
        Some(Ok(_)) => ("enter saves it in dash.model".to_string(), t.good()),
        Some(Err(e)) => (format!("{} {e}", t.cross()), t.bad()),
    };
    let lines = vec![
        Line::from(vec![
            Span::styled("> ", t.accent().add_modifier(Modifier::BOLD)),
            Span::styled(shown, t.bold()),
            Span::styled(t.sym("▏", "_"), t.accent()),
        ]),
        Line::from(Span::styled(pad(&status, inner_w, t.ellipsis()), style)),
        Line::raw(""),
        Line::from(Span::styled(
            pad("<provider>/<model>, e.g. github-copilot/claude-sonnet-5", inner_w, t.ellipsis()),
            t.muted(),
        )),
        Line::from(vec![
            Span::styled("Now ", t.muted()),
            Span::raw(super::truncate(&app.model_text(), inner_w.saturating_sub(4), t.ellipsis())),
        ]),
    ];
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(" Model of the rounds ", t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, popup);
    frame.render_widget(Paragraph::new(lines).block(block), popup);
}

/// `H`: the hold's note, one line, and the PR it holds.
pub fn render_hold(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let Some(input) = &app.hold_input else { return };
    let w = area.width.saturating_sub(4).min(72);
    let inner_w = w.saturating_sub(4) as usize;
    let r = PrRef::parse(&input.key);
    let pr = app.status.as_ref().and_then(|s| s.find(&input.key));
    let lines = vec![
        Line::from(vec![
            Span::styled("> ", t.accent().add_modifier(Modifier::BOLD)),
            Span::styled(tail(&input.note, inner_w.saturating_sub(3), t.ellipsis()), t.bold()),
            Span::styled(t.sym("▏", "_"), t.accent()),
        ]),
        Line::from(Span::styled(
            pad(
                if input.note.trim().is_empty() {
                    "Optional: a note, why it waits"
                } else {
                    "enter puts it on hold, with this note"
                },
                inner_w,
                t.ellipsis(),
            ),
            t.muted(),
        )),
        Line::raw(""),
        Line::from(vec![
            Span::styled(r.full(), t.bold()),
            Span::raw("  "),
            Span::raw(super::truncate(
                pr.map_or("", |p| p.title.as_str()),
                inner_w.saturating_sub(width(&r.full()) + 2),
                t.ellipsis(),
            )),
        ]),
        Line::from(Span::styled(
            pad("It moves to ON HOLD and is never hidden as stale. H takes it off.", inner_w, t.ellipsis()),
            t.muted(),
        )),
    ];
    let h = (lines.len() as u16 + 2).min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + 3.min(area.height.saturating_sub(h)), w, h);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(format!(" Hold {} ", r.short()), t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, popup);
    frame.render_widget(Paragraph::new(lines).block(block), popup);
}

/// The end of `input` in `room` columns: an ellipsis first when it is longer.
fn tail(input: &str, room: usize, ell: &str) -> String {
    if width(input) <= room {
        return input.to_string();
    }
    let mut kept: Vec<char> = Vec::new();
    let mut used = width(ell);
    for c in input.chars().rev() {
        let cw = unicode_width::UnicodeWidthChar::width(c).unwrap_or(0);
        if used + cw > room {
            break;
        }
        used += cw;
        kept.push(c);
    }
    format!("{ell}{}", kept.into_iter().rev().collect::<String>())
}

/// `:mute-stale`: the stale PRs in two groups, each with a box to check; the cursor's row in view (the list scrolls).
/// Without any: "No stale PRs to mute.". An account that could not be read: a line in red names it, with its error,
/// under where the list came from; empty, the list does not say there are none.
pub fn render_mute_stale(frame: &mut Frame, app: &mut App, area: Rect) {
    use crate::mute_stale::StaleGroup;
    let t = app.theme.clone();
    let Some(list) = app.mute_stale.as_mut() else { return };
    let w = area.width.saturating_sub(4).min(100);
    let inner_w = w.saturating_sub(4) as usize;
    let mut head = vec![
        Line::from(Span::styled(
            pad("Checked PRs join the ignore list. Nothing is posted on GitHub.", inner_w, t.ellipsis()),
            t.muted(),
        )),
        Line::from(Span::styled(pad(&list.source, inner_w, t.ellipsis()), t.muted())),
        Line::raw(""),
    ];
    let incomplete = !list.not_read.is_empty();
    if incomplete {
        let text = format!("{} Incomplete: could not read {}", t.cross(), list.not_read.join(", "));
        head.insert(2, Line::from(Span::styled(pad(&text, inner_w, t.ellipsis()), t.bad())));
    }
    if list.rows.is_empty() {
        // Nothing to check: what it would do is not said, where the list came from is (and what it lacks).
        head[0] = Line::from(Span::styled(
            if incomplete { "No stale PRs found, but the list is incomplete:" } else { "No stale PRs to mute." },
            t.bold(),
        ));
        if incomplete {
            // The account not read right under it, then where the list came from.
            head.swap(1, 2);
            head.insert(2, Line::raw(""));
        } else {
            head.insert(1, Line::raw(""));
        }
        head.pop();
        head.push(Line::from(Span::styled(
            pad("PRs already muted are not listed: :unmute lists them.", inner_w, t.ellipsis()),
            t.muted(),
        )));
        let h = (head.len() as u16 + 2).min(area.height.saturating_sub(4));
        let popup = Rect::new(area.x + (area.width - w) / 2, area.y + (area.height - h) / 2, w, h);
        frame.render_widget(Clear, popup);
        frame.render_widget(Paragraph::new(head).block(stale_block(&t)), popup);
        return;
    }

    // The body: each group's header, then its rows; the line of each row.
    let repo_w = list.rows.iter().map(|r| width(&PrRef::parse(&r.key).short())).max().unwrap_or(0).min(inner_w / 3);
    let age = |d: Option<i64>| d.map_or("? d".to_string(), |d| format!("{d} d"));
    let age_w = list.rows.iter().map(|r| width(&age(r.days))).max().unwrap_or(0);
    let mut body: Vec<Line> = Vec::new();
    // The cursor's row, and the first line to keep in view with it: its group's header when it is the first row.
    let (mut cursor_top, mut cursor_row) = (0, 0);
    for (gi, group) in StaleGroup::ALL.into_iter().enumerate() {
        if gi > 0 {
            body.push(Line::raw(""));
        }
        let (checked, all) = list.count(group);
        let header_line = body.len();
        body.push(Line::from(vec![
            Span::styled(group.title(), t.bold()),
            Span::styled(format!(" {} {checked} of {all} checked", t.sym("·", "-")), t.muted()),
        ]));
        if all == 0 {
            body.push(Line::from(Span::styled("  None.", t.muted())));
        }
        for (i, r) in list.rows.iter().enumerate().filter(|(_, r)| r.group == group) {
            let selected = i == list.cursor;
            if selected {
                let first = list.rows.iter().position(|x| x.group == group) == Some(i);
                cursor_row = body.len();
                cursor_top = if first { header_line } else { cursor_row };
            }
            let used = 2 + 4 + repo_w + 2 + age_w + 2;
            let style = if selected { t.bold() } else { Default::default() };
            body.push(Line::from(vec![
                if selected { Span::styled(t.bar(), t.accent()) } else { Span::raw(" ") },
                Span::raw(" "),
                Span::styled(if r.checked { "[x] " } else { "[ ] " }, if r.checked { t.accent() } else { t.muted() }),
                Span::styled(pad(&PrRef::parse(&r.key).short(), repo_w, t.ellipsis()), style),
                Span::raw("  "),
                Span::styled(format!("{:>age_w$}", age(r.days)), t.muted()),
                Span::raw("  "),
                Span::styled(super::truncate(&r.title, inner_w.saturating_sub(used), t.ellipsis()), style),
            ]));
        }
    }
    // The title line and the footer (its keys) stay in view.
    let max_h = area.height.saturating_sub(4);
    let h = (head.len() + body.len() + 4).min(max_h as usize) as u16;
    let visible = (h as usize).saturating_sub(head.len() + 4).max(1);
    let max_offset = body.len().saturating_sub(visible);
    // At the first row, the lines above it come into view too, and at the last row the lines below it (a group without
    // PRs: its header and "None."), as many as fit with the cursor's row: no "more" is left that the cursor can't reach.
    let (mut top, mut bottom) = (cursor_top, cursor_row);
    if list.cursor == 0 {
        top = cursor_row.saturating_sub(visible - 1);
    }
    if list.cursor + 1 == list.rows.len() {
        bottom = (body.len() - 1).min(cursor_row + visible - 1);
    }
    if top < list.offset {
        list.offset = top;
    }
    if bottom >= list.offset + visible {
        list.offset = bottom + 1 - visible;
    }
    list.offset = list.offset.min(max_offset);
    let offset = list.offset;
    let n = list.checked_keys().len();
    let total = list.rows.len();
    let below = offset + visible < body.len();

    let head_h = head.len();
    let mut lines = head;
    lines.extend(body.into_iter().skip(offset).take(visible));
    while lines.len() < head_h + visible {
        lines.push(Line::raw(""));
    }
    let mut more = Vec::new();
    if offset > 0 {
        more.push(format!("{} more", t.sym("↑", "^")));
    }
    if below {
        more.push(format!("{} more", t.sym("↓", "v")));
    }
    lines.push(Line::raw(""));
    let mut summary = vec![Span::styled(format!("{n} of {total} checked"), t.bold())];
    summary.push(Span::styled(
        if n > 0 { format!(" {} enter mutes them", t.sym("·", "-")) } else { String::new() },
        t.muted(),
    ));
    if !more.is_empty() {
        summary.push(Span::styled(format!(" {} {}", t.sym("·", "-"), more.join(" ")), t.muted()));
    }
    lines.push(Line::from(summary));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + (area.height - h) / 2, w, h);
    frame.render_widget(Clear, popup);
    frame.render_widget(Paragraph::new(lines).block(stale_block(&t)), popup);
}

fn stale_block(t: &crate::theme::Theme) -> Block<'static> {
    Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(" Mute stale PRs ", t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1))
}
