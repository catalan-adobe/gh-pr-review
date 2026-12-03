//! The PR list: group headers, then one row per PR.
//!
//! `▌ ● Churning   widgets #813 @mira-dev 14 …▅▆▅▅▅▆▆▄▅▅ ✎ ⚑stuck,big → #823 Title`

use super::sparkline::{Trend, sparkline, trend};
use super::{pad, truncate, width};
use crate::app::{App, ListRow};
use crate::keys::Focus;
use crate::model::{Label, Pr, PrRef};
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;

const SPARK_WIDTH: usize = 12;
const LABEL_WIDTH: usize = 10;

/// A short name for a flag, so three fit in a row.
pub fn flag_short(flag: &str) -> &str {
    match flag {
        "too-big" => "big",
        "approach-stuck" => "stuck",
        other => other,
    }
}

/// `#823` when both PRs are in the same repo, else `owner/repo#823`.
pub fn link_ref(from: &PrRef, to_key: &str) -> String {
    let to = PrRef::parse(to_key);
    if to.host == from.host && to.owner == from.owner && to.repo == from.repo {
        format!("#{}", to.number)
    } else {
        to.full()
    }
}

struct Widths {
    label: usize,
    repo: usize,
    number: usize,
    author: usize,
    unread: bool,
    rounds: usize,
    spark: usize,
}

pub fn render(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    if app.status.is_none() {
        let text = if app.status_error.is_some() {
            Line::from(Span::styled(" No data. See the error below.", t.muted()))
        } else {
            Line::from(Span::styled(format!(" Loading{}", t.ellipsis()), t.muted()))
        };
        frame.render_widget(Paragraph::new(text), area);
        return;
    }
    if app.rows.is_empty() {
        let text = if app.filter.is_empty() {
            let hidden = app.status.as_ref().map(|s| s.hidden.bots + s.hidden.stale + s.hidden.ignored).unwrap_or(0);
            format!(" Nothing here. {hidden} PRs hidden (bots, stale, ignored).")
        } else {
            format!(" No PR matches {:?}.", app.filter)
        };
        frame.render_widget(Paragraph::new(Span::styled(text, t.muted())), area);
        return;
    }

    app.scroll_list_into_view(area.height as usize);
    let status = app.status.as_ref().expect("checked above");
    // Size columns over the filtered list, not just the viewport, so they don't shift as it scrolls.
    let (repo, number, author, max_rounds) = app.rows.iter().fold((0, 0, 1, 0), |widths, row| {
        let ListRow::Pr(i) = row else { return widths };
        let Some(pr) = status.prs.get(*i) else { return widths };
        let r = pr.pr_ref();
        let (repo, number, author, rounds) = widths;
        (
            repo.max(width(&r.repo)),
            number.max(r.number.len() + 1),
            author.max(width(&pr.author) + 1),
            rounds.max(pr.rounds.len()),
        )
    });
    // A long repository name or login shouldn't crowd out the rest of the row.
    let name_limit = (usize::from(area.width) / 5).max(1);
    let unread = app.rows.iter().any(|row| match row {
        ListRow::Pr(i) => status.prs.get(*i).is_some_and(|pr| app.turn_reads.unread(pr)),
        _ => false,
    });
    let w = Widths {
        // Narrow lists keep the symbol and drop the label name.
        label: if area.width < 72 { 0 } else { LABEL_WIDTH },
        repo: repo.min(name_limit),
        number,
        author: author.min(name_limit),
        unread,
        rounds: max_rounds.to_string().len().max(2),
        spark: max_rounds.clamp(2, SPARK_WIDTH),
    };

    let selected = app.selected_row();
    let focused = app.focus == Focus::List || !app.detail_visible();
    let mut lines = Vec::with_capacity(area.height as usize);
    for row in app.rows.iter().skip(app.list_offset).take(area.height as usize) {
        let line = match row {
            ListRow::Header(g, n) => Line::from(vec![
                Span::raw("  "),
                Span::styled(g.title().to_uppercase(), t.accent().add_modifier(Modifier::BOLD)),
                Span::styled(format!(" {n}"), t.muted()),
            ]),
            ListRow::Pr(i) => {
                let Some(pr) = status.prs.get(*i) else {
                    continue;
                };
                let is_sel = selected.is_some_and(|s| app.rows.get(s) == Some(row));
                // One column of margin before the divider.
                pr_line(app, pr, &w, is_sel, focused, (area.width as usize).saturating_sub(1))
            }
        };
        lines.push(line);
    }
    frame.render_widget(Paragraph::new(lines), area);
}

fn pr_line(app: &App, pr: &Pr, w: &Widths, selected: bool, focused: bool, total: usize) -> Line<'static> {
    let t = &app.theme;
    let dim = pr.is_superseded() || pr.label == Label::Stale;
    let label_style = t.label(pr.label);
    let mut spans: Vec<Span<'static>> = Vec::new();

    let bar_style = if focused { t.accent() } else { t.muted() };
    spans.push(if selected { Span::styled(t.bar(), bar_style) } else { Span::raw(" ") });
    spans.push(Span::raw(" "));
    spans.push(Span::styled(t.label_symbol(pr.label), label_style));
    spans.push(Span::raw(" "));
    if w.label > 0 {
        spans.push(Span::styled(pad(pr.label.name(), w.label, t.ellipsis()), label_style));
        spans.push(Span::raw(" "));
    }
    let r = pr.pr_ref();
    let reference_style = if selected { t.bold() } else { Style::new() };
    spans.push(Span::styled(pad(&r.repo, w.repo, t.ellipsis()), reference_style));
    spans.push(Span::raw(" "));
    let number = format!("#{}", r.number);
    spans.push(Span::styled(format!("{number:>width$}", width = w.number), reference_style));
    spans.push(Span::raw(" "));
    if w.unread {
        spans.push(if app.turn_reads.unread(pr) {
            Span::styled(t.sym("•", "*"), t.accent().add_modifier(Modifier::BOLD))
        } else {
            Span::raw(" ")
        });
        spans.push(Span::raw(" "));
    }
    let creator = if pr.author.is_empty() { t.sym("—", "-").into() } else { format!("@{}", pr.author) };
    spans.push(Span::styled(pad(&creator, w.author, t.ellipsis()), t.muted()));
    spans.push(Span::raw(" "));
    let rounds = if pr.rounds.is_empty() { String::new() } else { pr.rounds.len().to_string() };
    spans.push(Span::styled(format!("{rounds:>width$}", width = w.rounds), t.muted()));
    spans.push(Span::raw(" "));
    let series = pr.blocking_series();
    let spark_style = match trend(&series) {
        Trend::Down => t.good(),
        Trend::NotDown => t.bad(),
        Trend::Unknown => t.muted(),
    };
    spans.push(Span::styled(pad(&sparkline(&series, w.spark, t.ascii), w.spark, ""), spark_style));
    spans.push(Span::raw(" "));

    let used: usize = spans.iter().map(Span::width).sum();
    let mut room = total.saturating_sub(used);
    let push = |spans: &mut Vec<Span<'static>>, text: String, style: Style, room: &mut usize| {
        let text = truncate(&text, *room, t.ellipsis());
        *room = room.saturating_sub(width(&text));
        spans.push(Span::styled(text, style));
    };
    // A job on the PR: running, or waiting in the queue.
    if let Some(job) = app.jobs.active_for(&pr.key) {
        let style = if job.state == crate::jobs::JobState::Running { t.accent() } else { t.muted() };
        let sym = if job.state == crate::jobs::JobState::Running { t.spinner() } else { t.sym("◌", ".") };
        push(&mut spans, format!("{sym} "), style, &mut room);
    }
    // Shepherd drafts wait for the PR (status's count): `I` lists them, `5` shows them.
    if pr.shepherd_pending > 0 {
        let n = if pr.shepherd_pending > 1 { pr.shepherd_pending.to_string() } else { String::new() };
        push(&mut spans, format!("{}{n} ", t.sym("✎", "%")), t.accent(), &mut room);
    }
    if !pr.flags.is_empty() {
        let flags: Vec<&str> = pr.flags.iter().map(|f| flag_short(f)).collect();
        push(&mut spans, format!("{}{} ", t.flag(), flags.join(",")), t.warn(), &mut room);
    }
    if let Some(next) = &pr.superseded_by {
        push(&mut spans, format!("{} {} ", t.arrow(), link_ref(&r, next)), Style::new(), &mut room);
    }
    if pr.draft {
        push(&mut spans, "draft ".into(), t.muted(), &mut room);
    }
    let title_style = if selected { t.bold() } else { Style::new() };
    push(&mut spans, pr.title.clone(), title_style, &mut room);

    let mut line = Line::from(spans);
    if dim {
        line = line.patch_style(t.dim());
    }
    line
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn links_are_short_inside_a_repo() {
        let from = PrRef::parse("github.com/acme/widgets#813");
        assert_eq!(link_ref(&from, "github.com/acme/widgets#823"), "#823");
        assert_eq!(link_ref(&from, "github.com/acme/api#1"), "acme/api#1");
    }
}
