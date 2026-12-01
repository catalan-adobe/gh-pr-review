//! The `:` command palette: every action by name, fuzzy-matched; and `:unmute`'s list of the ignore entries.

use super::{Lines, pad, width};
use crate::app::App;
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
