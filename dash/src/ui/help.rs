//! The `?` overlay: the live keymap, by area, built from the bindings in use.

use super::{Lines, pad};
use crate::app::App;
use crate::keys::{Action, Area, display_sequence};
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::Modifier;
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph};

pub fn lines(app: &App) -> Vec<Line<'static>> {
    let t = &app.theme;
    let mut out = Vec::new();
    for area in [Area::Move, Area::Views, Area::Pr, Area::Drafts, Area::Jobs] {
        let actions: Vec<Action> = Action::ALL.into_iter().filter(|a| a.area() == area).collect();
        let rows: Vec<(String, &str)> = actions
            .iter()
            .filter_map(|a| {
                let keys: Vec<String> = app.keymap.keys_for(*a).iter().map(|k| display_sequence(k, t.ascii)).collect();
                if keys.is_empty() { None } else { Some((keys.join(" "), a.title())) }
            })
            .collect();
        if rows.is_empty() {
            continue;
        }
        if !out.is_empty() {
            out.push(Line::raw(""));
        }
        out.push(Line::from(Span::styled(area.title(), t.accent().add_modifier(Modifier::BOLD))));
        for (keys, title) in rows {
            out.push(Line::from(vec![Span::styled(pad(&keys, 18, t.ellipsis()), t.bold()), Span::raw(title)]));
        }
    }
    out.push(Line::raw(""));
    out.push(Line::from(Span::styled("In the filter and the palette", t.accent().add_modifier(Modifier::BOLD))));
    let enter = if t.ascii { "enter" } else { "⏎" };
    let updown = if t.ascii { "up down" } else { "↑ ↓" };
    for (k, what) in [
        ("type", "Match repo, number, title, author, label, stage, next action, lane".to_string()),
        (updown, "Move the selection".into()),
        (enter, "Keep the filter / run the action".into()),
        ("esc", "Clear the filter / close".into()),
    ] {
        out.push(Line::from(vec![Span::styled(pad(k, 18, ""), t.bold()), Span::raw(what)]));
    }
    out.push(Line::raw(""));
    out.push(Line::from(Span::styled(
        "In a dialog: enter chooses, tab moves, y says yes, esc or n cancels. The Jobs keys work in J.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "a, w, d and e hand the terminal over (the agent, $SHELL, $PAGER, $EDITOR) until the program exits.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        ":unmute (palette) removes an ignore entry; :mute-stale mutes stale PRs in bulk. Keys: dash.keys.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "m sets the rounds' model, dash.model (<provider>/<model>; empty: gh pr-review's), in the r/p dialog too.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "H on a PR held through its lane offers to take the lane off hold. z folds a group for the session.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "v shows the lanes: H on a lane's header holds the lane. :lanes renames, deletes and reorders them.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "The mouse, in the lane view: a click selects, the wheel moves, a PR dragged onto a lane moves there.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "esc cancels a drag. By repository the terminal selects text; :mouse off: in both views.",
        t.muted(),
    )));
    out.push(Line::from(Span::styled(
        "A, E and X act on the draft on screen: in the inbox (I), and in the selected PR's Shepherd tab (5).",
        t.muted(),
    )));
    out
}

pub fn render(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let content = lines(app);
    let w = area.width.saturating_sub(4).min(92);
    let h = (content.len() as u16 + 2).min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + (area.height - h) / 2, w, h);
    let max_scroll = (content.len() as u16).saturating_sub(h.saturating_sub(2));
    app.help_scroll = app.help_scroll.min(max_scroll);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(" Keys ", t.accent().add_modifier(Modifier::BOLD))))
        .title(Line::from(Span::styled(" esc closes ", t.muted())).right_aligned());
    frame.render_widget(Clear, popup);
    frame.render_widget(
        Paragraph::new(content)
            .block(block.padding(ratatui::widgets::Padding::horizontal(1)))
            .scroll((app.help_scroll, 0)),
        popup,
    );
}
