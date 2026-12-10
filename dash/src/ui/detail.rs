//! The detail pane: a title, the tabs, and the selected tab's content.

use super::list::link_ref;
use super::markdown;
use super::{pad, truncate};
use crate::app::{App, Freshness, ShowState, Tab};
use crate::grouping::GroupId;
use crate::keys::Focus;
use crate::model::{
    Blocking, Finding, FindingGroup, Label, Pr, RoundRecord, Show, Thread, ThreadState, Who, age, listed_findings,
    parse_time,
};
use crate::theme::Theme;
use ratatui::Frame;
use ratatui::buffer::CellWidth;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Paragraph, Wrap};
use std::rc::Rc;

const KEY_WIDTH: usize = 10;
const TITLE_ROWS: u16 = 2;
const TAB_ROW: u16 = 1 + TITLE_ROWS;
const BODY_ROW: u16 = TAB_ROW + 2;

/// The selected PR's `show --json`: loaded, still loading (`None`), or failed.
type Detail = Result<Option<Rc<Show>>, String>;

pub fn render(frame: &mut Frame, app: &mut App, area: Rect) {
    if area.height == 0 || area.width < 10 {
        return;
    }
    let t = app.theme.clone();
    let Some(pr) = app.selected_pr().cloned() else {
        // On a lane's header, what can be done with the lane.
        let msg = match app.selected_header().map(|h| &h.id) {
            _ if app.status.is_none() => String::new(),
            Some(GroupId::Lane(lane)) => {
                format!("Lane {lane}: H puts it on hold; :lanes renames, deletes or moves it.")
            }
            Some(GroupId::HeldLane(lane)) => format!("Lane {lane}, on hold: H takes it off hold."),
            _ => "No PR selected.".into(),
        };
        frame.render_widget(Paragraph::new(Span::styled(msg, t.muted())).wrap(Wrap { trim: false }), area);
        return;
    };
    let focused = app.focus == Focus::Detail;

    let reference = truncate(&pr.pr_ref().full(), area.width.into(), t.ellipsis());
    frame.render_widget(Paragraph::new(Line::styled(reference, t.bold())), Rect { height: 1, ..area });
    if area.height > 1 {
        let title = title_lines(&pr.title, area.width.into(), t.ellipsis()).map(Line::raw);
        let height = TITLE_ROWS.min(area.height - 1);
        frame.render_widget(Paragraph::new(Text::from(Vec::from(title))), Rect { y: area.y + 1, height, ..area });
    }
    // In a very short terminal, show the part of the header that fits without drawing into the footer.
    if area.height <= BODY_ROW {
        app.detail.content_height = 0;
        app.detail.view_height = 0;
    }
    if area.height <= TAB_ROW {
        return;
    }

    let state = app.selected_show();
    // Tabs, then whether the detail shown is the current list's: being read again, or kept after reading it failed.
    let mut tabs = Vec::new();
    for (i, tab) in Tab::ALL.iter().enumerate() {
        let active = *tab == app.tab;
        let style = match (active, focused) {
            (true, true) => t.accent().add_modifier(Modifier::BOLD | Modifier::UNDERLINED),
            (true, false) => t.bold().add_modifier(Modifier::UNDERLINED),
            _ => t.muted(),
        };
        tabs.push(Span::styled(format!("{} {}", i + 1, tab.title()), style));
        tabs.push(Span::raw("  "));
    }
    match &state {
        Some(ShowState::Loaded(_, Freshness::Updating)) => {
            tabs.push(Span::styled(format!("{} updating", t.spinner()), t.muted()));
        }
        // The error is on the message line, in full.
        Some(ShowState::Loaded(_, Freshness::Stale(_))) => {
            tabs.push(Span::styled(format!("{} stale", t.cross()), t.bad()));
        }
        _ => {}
    }
    frame.render_widget(Paragraph::new(Line::from(tabs)), Rect { y: area.y + TAB_ROW, height: 1, ..area });

    if area.height <= BODY_ROW {
        return;
    }
    let body = Rect { y: area.y + BODY_ROW, height: area.height - BODY_ROW, ..area };
    let show = match state {
        Some(ShowState::Loaded(s, _)) => Ok(Some(s)),
        Some(ShowState::Failed(e)) => Err(e),
        Some(ShowState::Loading) | None => Ok(None),
    };
    let width = body.width as usize;

    let (text, wrap): (Text<'static>, bool) = match app.tab {
        Tab::Overview => (overview(app, &pr, &show, width), true),
        Tab::Rounds => match app.detail.round_view {
            Some(round) => (round_body(&t, &pr, &show, round, width), true),
            None => {
                let text = rounds_table(app, &pr, &show, focused, width);
                // Keep the cursor row in view (3 lines of heading above the rows).
                let need = (app.detail.cursor as u16 + 3).saturating_sub(body.height.saturating_sub(1));
                app.detail.scroll = need;
                (text, false)
            }
        },
        Tab::Findings => {
            let (text, selected) = findings(&t, &show, app.detail.cursor, focused, width);
            // Keep the selected finding in view.
            if let Some(line) = selected.map(|l| l as u16) {
                let height = body.height.max(1);
                if line < app.detail.scroll {
                    app.detail.scroll = line;
                } else if line >= app.detail.scroll + height {
                    app.detail.scroll = line + 1 - height;
                }
            }
            (text, false)
        }
        Tab::Threads => (threads(&t, &show, app.detail.threads_unfolded, width), false),
        Tab::Shepherd => (shepherd(app, &pr, width), true),
    };

    let mut para = Paragraph::new(text);
    if wrap {
        para = para.wrap(Wrap { trim: false });
    }
    let content_height = para.line_count(body.width) as u16;
    app.detail.content_height = content_height;
    app.detail.view_height = body.height;
    let max = content_height.saturating_sub(body.height);
    // The reader's place is clamped against the detail itself only: not against a placeholder shown while it loads,
    // which would send the reader back to the top.
    let scroll = if matches!(show, Ok(Some(_))) || app.tab == Tab::Shepherd {
        app.detail.scroll = app.detail.scroll.min(max);
        app.detail.scroll
    } else {
        app.detail.scroll.min(max)
    };
    frame.render_widget(para.scroll((scroll, 0)), body);
}

/// Fit the title in two rows, preferring to break at whitespace. Split an overlong word on a grapheme boundary.
fn title_lines(title: &str, columns: usize, ellipsis: &str) -> [String; 2] {
    fn fit(title: &str, columns: usize) -> (usize, usize) {
        let mut end = 0;
        let mut space = 0;
        let mut used = 0;
        let text = Span::raw(title);
        for g in text.styled_graphemes(Style::default()) {
            let w = usize::from(g.symbol.cell_width());
            if g.symbol == " " {
                space = end;
            }
            if used + w > columns {
                break;
            }
            used += w;
            end += g.symbol.len();
        }
        (end, space)
    }

    let title: String = title.chars().filter(|c| !c.is_control() || c.is_whitespace()).collect();
    let title = title.split_whitespace().collect::<Vec<_>>().join(" ");
    let (end, space) = fit(&title, columns);
    if end == title.len() {
        return [title, String::new()];
    }
    // Prefer a word break, unless it would hide text that a hard break could fit on the second row.
    let fits_from = |start| {
        let rest = title[start..].trim_start();
        fit(rest, columns).0 == rest.len()
    };
    let break_at = if space != 0 && (fits_from(space) || !fits_from(end)) { space } else { end };
    let (first, rest) = title.split_at(break_at);
    let rest = rest.trim_start();
    let last = if fit(rest, columns).0 == rest.len() {
        rest.to_string()
    } else {
        let (end, _) = fit(rest, columns.saturating_sub(ellipsis.cell_width().into()));
        format!("{}{ellipsis}", rest[..end].trim_end())
    };
    [first.to_string(), last]
}

/// Word-wraps styled spans into lines of at most `width` columns.
pub fn wrap_spans(spans: Vec<Span<'static>>, width: usize) -> Vec<Vec<Span<'static>>> {
    let width = width.max(8);
    let mut lines: Vec<Vec<Span<'static>>> = vec![Vec::new()];
    let mut used = 0;
    for span in spans {
        let style = span.style;
        // Keep the spaces with the words so the text reads the same when it fits.
        let mut rest: &str = &span.content;
        while !rest.is_empty() {
            let first = rest.chars().next().map_or(1, char::len_utf8);
            let end = rest[first..].find(' ').map_or(rest.len(), |i| i + first);
            let word = &rest[..end];
            rest = &rest[end..];
            let w = super::width(word);
            if used + w > width && used > 0 {
                lines.push(Vec::new());
                used = 0;
                let trimmed = word.trim_start();
                used += super::width(trimmed);
                lines.last_mut().expect("pushed").push(Span::styled(trimmed.to_string(), style));
                continue;
            }
            used += w;
            lines.last_mut().expect("not empty").push(Span::styled(word.to_string(), style));
        }
    }
    lines
}

/// A key and its value; long values wrap under the value column.
pub(super) fn kv(theme: &Theme, key: &str, value: Vec<Span<'static>>, width: usize) -> Vec<Line<'static>> {
    wrap_spans(value, width.saturating_sub(KEY_WIDTH))
        .into_iter()
        .enumerate()
        .map(|(i, spans)| {
            let head = if i == 0 { pad(key, KEY_WIDTH, "") } else { " ".repeat(KEY_WIDTH) };
            let mut line = vec![Span::styled(head, theme.muted())];
            line.extend(spans);
            Line::from(line)
        })
        .collect()
}

fn status_line(theme: &Theme, show: &Detail) -> Option<Line<'static>> {
    match show {
        Err(e) => Some(Line::from(vec![
            Span::styled(format!("{} ", theme.cross()), theme.bad()),
            Span::styled(e.clone(), theme.bad()),
        ])),
        Ok(None) => Some(Line::from(Span::styled(format!("Loading the detail{}", theme.ellipsis()), theme.muted()))),
        Ok(Some(_)) => None,
    }
}

fn approach_name(a: Option<&str>) -> String {
    match a {
        Some("questionable") => "Questionable".into(),
        Some("sound") => "Sound".into(),
        Some("rethink") => "Rethink".into(),
        Some("skipped") => "Skipped".into(),
        Some(other) if !other.is_empty() => {
            let mut c = other.chars();
            c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
        }
        _ => "-".into(),
    }
}

fn ready_name(r: Option<&str>) -> &'static str {
    match r {
        Some("yes") => "Yes",
        Some("yes-with-fixes") => "With fixes",
        Some("no") => "No",
        _ => "-",
    }
}

/// `Questionable ×12 → Rethink → Questionable`.
pub fn approach_trend(approaches: &[Option<&str>], arrow: &str, times: &str) -> String {
    let mut runs: Vec<(String, usize)> = Vec::new();
    for a in approaches {
        let name = approach_name(*a);
        match runs.last_mut() {
            Some((n, c)) if *n == name => *c += 1,
            _ => runs.push((name, 1)),
        }
    }
    runs.into_iter()
        .map(|(n, c)| if c > 1 { format!("{n} {times}{c}") } else { n })
        .collect::<Vec<_>>()
        .join(&format!(" {arrow} "))
}

/// Whose turn it is and why: `yours: 2 commits since round 2`.
pub fn turn_text(pr: &Pr) -> String {
    let who = match pr.turn.who {
        Who::Me => "yours",
        Who::Author => "the author's",
        Who::Merge => "ready to merge",
        Who::Others => "someone else's",
    };
    match &pr.turn.reason {
        Some(r) if !r.is_empty() => format!("{who}: {r}"),
        _ => who.to_string(),
    }
}

fn thousands(n: u64) -> String {
    let s = n.to_string();
    let mut out = String::new();
    for (i, c) in s.chars().enumerate() {
        if i > 0 && (s.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

/// "#813 (14 rounds, Churning)" when the other PR is in the list.
fn linked(app: &App, pr: &Pr, key: &str) -> String {
    let reference = link_ref(&pr.pr_ref(), key);
    match app.status.as_ref().and_then(|s| s.find(key)) {
        Some(other) => format!("{reference} ({} rounds, {})", other.rounds.len(), other.label.name()),
        None => reference,
    }
}

fn overview(app: &App, pr: &Pr, show: &Detail, width: usize) -> Text<'static> {
    let t = &app.theme;
    let dot = format!(" {} ", t.dot());
    let mut lines = Vec::new();

    // As in Rounds, use the detail when loaded (even if it has no rounds). The detail and list refresh can arrive
    // in either order. Keep explicit list-only labels, but a relationship to a replacement is not a label.
    let detail = show.as_ref().ok().and_then(Option::as_deref);
    let round_count = detail.map_or(pr.rounds.len(), |s| s.rounds.len());
    let decision = detail.and_then(|s| s.decision.as_deref());
    let label = match (detail, pr.label, round_count) {
        (_, label @ (Label::Stale | Label::Superseded), _) | (None, label, _) => Some(label),
        // The list may already have the first round. Don't pair its newer loop label with zero rounds.
        (Some(_), label, 0) => matches!(label, Label::New | Label::InReview).then_some(label),
        (Some(_), label, _) => Some(decision.map_or(label, |d| d.label.unwrap_or(Label::InReview))),
    };
    let mut flags: Vec<&str> =
        decision.map_or(pr.flags.as_slice(), |d| d.flags.as_slice()).iter().map(String::as_str).collect();
    // `ignored` comes from status's filtering, never from the loop decision in show.
    if decision.is_some() && pr.flags.iter().any(|f| f == "ignored") && !flags.contains(&"ignored") {
        flags.push("ignored");
    }
    let loop_check = if round_count > 0 { decision.or(pr.loop_check.as_ref()) } else { None };
    let (blocking, approaches): (Vec<_>, Vec<_>) = match detail {
        Some(s) => s.rounds.iter().map(|r| (r.blocking(), r.approach.as_deref())).unzip(),
        None => pr.rounds.iter().map(|r| (r.blocking_value(), r.approach.as_deref())).unzip(),
    };
    // Code-review rounds only: a Rethink has no count, an unknown count is `?`.
    let reviewed: Vec<_> = blocking.into_iter().filter(|b| *b != Blocking::NoReview).collect();
    let mut loop_spans = Vec::new();
    if let Some(label) = label {
        loop_spans.push(Span::styled(format!("{} {}", t.label_symbol(label), label.name()), t.label(label)));
    }
    let separator = if label.is_some() { dot.as_str() } else { "" };
    loop_spans.push(Span::raw(format!("{separator}{round_count} round{}", if round_count == 1 { "" } else { "s" })));
    match reviewed.as_slice() {
        [] => {}
        [only] => loop_spans.push(Span::raw(format!("{dot}blocking {}", blocking_text(*only)))),
        [first, .., last] => loop_spans.push(Span::raw(format!(
            "{dot}blocking {} {} {}",
            blocking_text(*first),
            t.arrow(),
            blocking_text(*last)
        ))),
    }
    lines.extend(kv(t, "Loop", loop_spans, width));
    if !flags.is_empty() {
        lines.extend(kv(t, "Flags", vec![Span::styled(format!("{} {}", t.flag(), flags.join(&dot)), t.warn())], width));
    }
    if !approaches.is_empty() {
        lines.extend(kv(
            t,
            "Approach",
            vec![Span::raw(approach_trend(&approaches, t.arrow(), t.sym("×", "x")))],
            width,
        ));
    }
    let stage = pr.stage();
    let mut next = vec![Span::styled(stage.name(), t.stage(stage)), Span::raw(format!("{dot}{}", pr.verb()))];
    if let Some(at) = pr.since().and_then(parse_time) {
        next.push(Span::styled(format!("{dot}since {}", age(app.now - at)), t.muted()));
    }
    lines.extend(kv(t, "Stage", next, width));
    if let Some(hold) = &pr.hold {
        let mut v = vec![Span::styled("on hold", t.warn())];
        if let Some(lane) = &hold.lane {
            v.push(Span::raw(" with its lane "));
            v.push(Span::styled(lane.clone(), t.accent()));
        }
        if let Some(day) = &hold.since {
            v.push(Span::raw(format!(" since {day}")));
        }
        if let Some(note) = hold.note.as_deref().filter(|n| !n.is_empty()) {
            v.push(Span::raw(format!(": {note}")));
        }
        lines.extend(kv(t, "Hold", v, width));
    }
    if let Some(lane) = pr.lane.as_ref().filter(|_| pr.hold.as_ref().is_none_or(|h| h.lane.is_none())) {
        lines.extend(kv(t, "Lane", vec![Span::styled(lane.clone(), t.accent())], width));
    }
    let turn_style = if pr.turn.who == Who::Me { t.accent() } else { Style::new() };
    lines.extend(kv(t, "Turn", vec![Span::styled(turn_text(pr), turn_style)], width));
    // The CLI's advice for the next round, when it gives one: the dashboard makes up none.
    if let Some(s) = loop_check.and_then(|lc| lc.suggestion.clone()).filter(|s| !s.trim().is_empty()) {
        lines.extend(kv(t, "Next", vec![Span::raw(s)], width));
    }
    // A plain "run" says nothing the label does not.
    if let Some(lc) = loop_check.filter(|lc| lc.decision.as_deref() != Some("run")) {
        let mut v = Vec::new();
        if let Some(d) = &lc.decision {
            let style = match d.as_str() {
                "stop" => t.bad().add_modifier(Modifier::BOLD),
                "warn" => t.warn(),
                _ => t.muted(),
            };
            let next = lc.next_round.map(|n| format!(" before round {n}")).unwrap_or_default();
            v.push(Span::styled(d.clone(), style));
            v.push(Span::raw(next));
        }
        if let Some(reason) = lc.reason.as_deref().filter(|r| !r.is_empty()) {
            v.push(Span::raw(format!("{}{reason}", if v.is_empty() { "" } else { ": " })));
        }
        if !v.is_empty() {
            lines.extend(kv(t, "Check", v, width));
        }
    }
    if let Some(of) = &pr.restart_of {
        lines.extend(kv(t, "Restart", vec![Span::raw(format!("of {}", linked(app, pr, of)))], width));
    }
    if let Some(by) = &pr.superseded_by {
        lines.extend(kv(t, "Replaced", vec![Span::styled(format!("by {}", linked(app, pr, by)), t.warn())], width));
    }
    if let Some(job) = app.jobs.active_for(&pr.key) {
        lines.extend(kv(t, "Job", super::jobs::job_summary(app, job), width));
    }
    lines.push(Line::raw(""));

    let mut size = Vec::new();
    if let Some(s) = &pr.size {
        // A count the CLI could not read is `?`, never 0.
        let n = |v: Option<u64>| v.map_or("?".to_string(), thousands);
        size.push(Span::styled(format!("+{}", n(s.additions)), t.good()));
        size.push(Span::raw(" "));
        size.push(Span::styled(format!("-{}", n(s.deletions)), t.bad()));
        size.push(Span::raw(format!("{dot}{} files", n(s.files))));
    }
    if let Some(c) = &pr.checks {
        let style = match c.as_str() {
            "success" => t.good(),
            "failure" | "error" => t.bad(),
            _ => t.warn(),
        };
        if !size.is_empty() {
            size.push(Span::raw(dot.clone()));
        }
        size.push(Span::raw("checks "));
        size.push(Span::styled(c.clone(), style));
    }
    if pr.draft {
        size.push(Span::styled(format!("{dot}draft"), t.muted()));
    }
    if !size.is_empty() {
        lines.extend(kv(t, "Size", size, width));
    }
    let mut people = format!("by {}", pr.author);
    if !pr.roles.is_empty() {
        people.push_str(&format!("{dot}you: {}", pr.roles.join(", ")));
    }
    if let Some(acc) = &pr.account {
        people.push_str(&format!("{dot}as {acc}"));
    }
    lines.extend(kv(t, "People", vec![Span::raw(people)], width));
    let th = &pr.threads;
    if th.open + th.outdated_unresolved + th.resolved > 0 {
        let text = format!("{} open{dot}{} outdated{dot}{} resolved", th.open, th.outdated_unresolved, th.resolved);
        lines.extend(kv(t, "Threads", vec![Span::raw(text)], width));
    }
    if let Some(w) = &pr.worktree {
        lines.extend(kv(t, "Worktree", vec![Span::styled(w.clone(), t.muted())], width));
    }
    if pr.shepherd_pending > 0 {
        let n = pr.shepherd_pending;
        let text = format!("{n} draft{} pending", if n == 1 { "" } else { "s" });
        lines.extend(kv(t, "Shepherd", vec![Span::styled(text, t.accent())], width));
    }
    let when = |s: &Option<String>| s.as_deref().and_then(parse_time).map(|at| age(app.now - at));
    let mut dates = Vec::new();
    if let Some(u) = when(&pr.updated_at) {
        dates.push(format!("updated {u} ago"));
    }
    if let Some(c) = when(&pr.created_at) {
        dates.push(format!("opened {c} ago"));
    }
    if !dates.is_empty() {
        lines.extend(kv(t, "Dates", vec![Span::raw(dates.join(&dot))], width));
    }
    if !pr.url.is_empty() {
        lines.extend(kv(t, "URL", vec![Span::styled(pr.url.clone(), t.muted())], width));
    }

    lines.push(Line::raw(""));
    match show {
        Ok(Some(s)) => {
            if let Some(d) = s.description.as_deref().filter(|d| !d.trim().is_empty()) {
                lines.push(Line::from(Span::styled("Description", t.bold())));
                lines.extend(markdown::render(d, t).lines);
            }
        }
        other => lines.extend(status_line(t, other)),
    }
    Text::from(lines)
}

/// A blocking count for a person: the number, `?` when unknown, `-` without a code review.
fn blocking_text(b: Blocking) -> String {
    match b {
        Blocking::Count(n) => n.to_string(),
        Blocking::Unknown => "?".into(),
        Blocking::NoReview => "-".into(),
    }
}

/// A count of a code review: the number, or `?` when the record says it is unknown (never 0).
fn count_text(n: Option<u32>) -> String {
    n.map_or("?".into(), |n| n.to_string())
}

fn mode_short(mode: Option<&str>) -> &str {
    match mode {
        Some("incremental") => "incr",
        Some("rebased") => "rebase",
        Some(m) => m,
        None => "-",
    }
}

/// One table row of the Rounds tab, from the full record or, until the detail loads, the list summary.
struct RoundRow {
    round: u32,
    at: Option<String>,
    head: Option<String>,
    /// The `+c` cell: the commits since the previous round.
    commits: String,
    approach: Option<String>,
    ready: Option<String>,
    ready_overridden: bool,
    /// Critical, Important and Minor.
    counts: [Option<u32>; 3],
    blocking: Blocking,
    label: Option<Label>,
    mode: Option<String>,
    source: Option<String>,
}

fn round_rows(pr: &Pr, show: &Detail) -> Vec<RoundRow> {
    // A loaded detail is the truth, without rounds too: the list's summaries are only for while it loads.
    if let Ok(Some(s)) = show {
        return s
            .rounds
            .iter()
            .enumerate()
            .map(|(i, r)| RoundRow {
                round: r.round,
                at: r.posted_at.clone(),
                head: r.head_sha.clone(),
                commits: commits_text(i, r.commits_since),
                approach: r.approach.clone(),
                ready: r.ready.clone(),
                ready_overridden: r.ready_overridden,
                counts: [r.counts.critical, r.counts.important, r.counts.minor],
                blocking: r.blocking(),
                label: s.label_of(r.round),
                mode: r.mode.clone(),
                source: r.source.clone(),
            })
            .collect();
    }
    pr.rounds
        .iter()
        .map(|r| RoundRow {
            round: r.round,
            at: r.at.clone(),
            head: r.head.clone(),
            commits: String::new(),
            approach: r.approach.clone(),
            ready: r.ready.clone(),
            ready_overridden: false,
            counts: [r.critical, r.important, r.minor],
            blocking: r.blocking_value(),
            label: None,
            mode: None,
            source: r.source.clone(),
        })
        .collect()
}

/// The commits since the previous round, of the record at `index` in `show --json`: `null` is nothing to count for
/// the first record, and unknown (`?`, never 0) for a later one, such as after a force-push.
fn commits_text(index: usize, commits_since: Option<u32>) -> String {
    match commits_since {
        Some(n) => n.to_string(),
        None if index == 0 => String::new(),
        None => "?".into(),
    }
}

/// `2026-11-24T08:37:12Z` → `11-24 08:37`.
fn short_date(s: Option<&str>) -> String {
    match s {
        Some(s) => match (s.get(5..10), s.get(11..16)) {
            (Some(day), Some(time)) => format!("{day} {time}"),
            _ => s.to_string(),
        },
        None => "-".into(),
    }
}

fn rounds_table(app: &App, pr: &Pr, show: &Detail, focused: bool, _width: usize) -> Text<'static> {
    let t = &app.theme;
    let rows = round_rows(pr, show);
    let mut lines = Vec::new();
    if rows.is_empty() {
        lines.push(Line::from(Span::styled("No gh-pr-review rounds on this PR yet.", t.muted())));
        lines.extend(status_line(t, show).filter(|_| show.is_err()));
        return Text::from(lines);
    }
    lines.push(Line::from(Span::styled(
        "   # Date        Commit  +c Approach     Ready  C  I  M Blk L Mode   Source",
        t.muted().add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::raw(""));
    let max_blocking = rows.iter().filter_map(|r| r.blocking.count()).max().unwrap_or(0);
    for (i, r) in rows.iter().enumerate() {
        let selected = i == app.detail.cursor;
        let reviewed = r.blocking != Blocking::NoReview;
        let cell = |v: Option<u32>| if reviewed { count_text(v) } else { "-".into() };
        let marker =
            if selected { Span::styled(t.bar(), if focused { t.accent() } else { t.muted() }) } else { Span::raw(" ") };
        let approach_style = match r.approach.as_deref() {
            Some("rethink") => t.bad(),
            Some("questionable") => t.warn(),
            Some("sound") => t.good(),
            _ => t.muted(),
        };
        let ready_style = match r.ready.as_deref() {
            _ if r.ready_overridden => t.warn(),
            Some("yes") => t.good(),
            Some("yes-with-fixes") => t.accent(),
            _ => Style::new(),
        };
        let ready = ready_short(r.ready.as_deref(), r.ready_overridden);
        let blk_style = match r.blocking {
            Blocking::NoReview => t.muted(),
            Blocking::Unknown => t.warn(),
            Blocking::Count(0) => t.good(),
            Blocking::Count(b) if b == max_blocking => t.bad().add_modifier(Modifier::BOLD),
            Blocking::Count(_) => Style::new(),
        };
        let label = match r.label {
            Some(l) => Span::styled(t.label_symbol(l), t.label(l)),
            None => Span::raw(" "),
        };
        let num_style = if selected { t.bold() } else { Style::new() };
        let head: String = r.head.as_deref().unwrap_or("-").chars().take(7).collect();
        lines.push(Line::from(vec![
            marker,
            Span::styled(format!("{:>3}", r.round), num_style),
            Span::raw(" "),
            Span::raw(pad(&short_date(r.at.as_deref()), 11, "")),
            Span::raw(" "),
            Span::styled(pad(&head, 7, ""), t.muted()),
            Span::raw(format!(" {:>2} ", r.commits)),
            Span::styled(pad(&approach_name(r.approach.as_deref()), 12, ""), approach_style),
            Span::raw(" "),
            Span::styled(pad(ready, 5, ""), ready_style),
            Span::raw(format!(" {:>2} {:>2} {:>2} ", cell(r.counts[0]), cell(r.counts[1]), cell(r.counts[2]))),
            Span::styled(format!("{:>3}", blocking_text(r.blocking)), blk_style),
            Span::raw(" "),
            label,
            Span::raw(" "),
            Span::styled(pad(mode_short(r.mode.as_deref()), 6, ""), t.muted()),
            Span::raw(" "),
            Span::styled(r.source.clone().unwrap_or_default(), t.muted()),
        ]));
    }
    lines.push(Line::raw(""));
    let mut notes = Vec::new();
    if rows.iter().any(|r| r.blocking == Blocking::Unknown) {
        notes.push("? unknown count".to_string());
    }
    if rows.iter().any(|r| r.ready_overridden) {
        notes.push("* said ready, the record overrode it".to_string());
    }
    if !notes.is_empty() {
        lines.push(Line::from(Span::styled(notes.join(&format!(" {} ", t.dot())), t.muted())));
    }
    if let Ok(Some(s)) = show
        && !s.ignored.is_empty()
    {
        let mut who: Vec<String> =
            s.ignored.iter().map(|i| format!("@{}", i.login.as_deref().unwrap_or("ghost"))).collect();
        who.sort();
        who.dedup();
        let n = s.ignored.len();
        lines.push(Line::from(Span::styled(
            format!(
                "Ignored: {n} generated review{} by {} (not a member or collaborator of the repo)",
                if n == 1 { "" } else { "s" },
                who.join(", ")
            ),
            t.muted(),
        )));
    }
    let hint = if matches!(show, Ok(Some(_))) {
        let key = app.keymap.hint(crate::keys::Action::Open, t.ascii).unwrap_or_else(|| "enter".into());
        Line::from(vec![Span::styled(key, t.accent()), Span::styled(" shows the round's review", t.muted())])
    } else {
        status_line(t, show).unwrap_or_default()
    };
    lines.push(hint);
    Text::from(lines)
}

/// Why the record overrode a review's yes. A Critical count above 0 names it; otherwise (a round posted when any
/// open blocker overrode a yes, or one read back with blockers of unknown severity) the open blockers.
fn override_reason(r: &RoundRecord) -> String {
    match (r.counts.critical, r.counts.open_blocking) {
        (Some(1), _) => "a Critical finding is open".to_string(),
        (Some(c), _) if c > 1 => format!("{c} Critical findings are open"),
        (_, Some(1)) => "a blocking finding was open".to_string(),
        (_, Some(b)) if b > 1 => format!("{b} blocking findings were open"),
        _ => "blocking findings were open".to_string(),
    }
}

/// The Ready column: five characters, `*` when the review said ready and the record overrode it.
fn ready_short(r: Option<&str>, overridden: bool) -> &'static str {
    match (r, overridden) {
        (Some("yes"), true) => "Yes*",
        (Some("yes-with-fixes"), true) => "Fix*",
        (Some("yes-with-fixes"), false) => "Fixes",
        (other, _) => ready_name(other),
    }
}

/// The facts of a round's record, above its review: how it was reviewed, its counts and the loop.
fn round_facts(t: &Theme, show: &Show, r: &RoundRecord, width: usize) -> Vec<Line<'static>> {
    let dot = format!(" {} ", t.dot());
    let mut lines = Vec::new();

    let mut review = Vec::new();
    if let Some(mode) = &r.mode {
        review.push(match r.mode_reason.as_deref().filter(|m| !m.is_empty()) {
            Some(why) => format!("{mode} ({why})"),
            None => mode.clone(),
        });
    }
    if let Some(source) = &r.source {
        review.push(format!("source {source}"));
    }
    if let Some(who) = &r.reviewer {
        review.push(format!("by {who}"));
    }
    if !review.is_empty() {
        lines.extend(kv(t, "Review", vec![Span::raw(review.join(&dot))], width));
    }

    if r.is_code_review() {
        let c = &r.counts;
        let mut counts = vec![Span::styled(
            format!("blocking {}", blocking_text(r.blocking())),
            if r.blocking() == Blocking::Unknown { t.warn() } else { t.bold() },
        )];
        let mut rest = vec![
            format!("{} critical", count_text(c.critical)),
            format!("{} important", count_text(c.important)),
            format!("{} minor", count_text(c.minor)),
        ];
        // The changes since the last round: only the known, non-zero ones.
        for (n, what) in [
            (c.new, "new"),
            (c.fixed, "fixed"),
            (c.declined, "declined"),
            (c.regressed, "regressed"),
            (c.later, "for later"),
            (c.unverified, "not re-checked"),
        ] {
            if let Some(n) = n.filter(|n| *n > 0) {
                rest.push(format!("{n} {what}"));
            }
        }
        counts.push(Span::raw(format!("{dot}{}", rest.join(&dot))));
        lines.extend(kv(t, "Counts", counts, width));
        if r.blocking() == Blocking::Unknown {
            lines.extend(kv(
                t,
                "",
                vec![Span::styled("unknown, not 0: there is no reliable count for this round", t.muted())],
                width,
            ));
        }
    } else {
        lines.extend(kv(
            t,
            "Counts",
            vec![Span::styled("no code review (the approach needs a rethink)", t.muted())],
            width,
        ));
    }

    let mut lp = Vec::new();
    if let Some(l) = show.label_of(r.round) {
        lp.push(Span::styled(format!("{} {}", t.label_symbol(l), l.name()), t.label(l)));
    }
    if let Some(state) = &r.loop_state {
        if !state.flags.is_empty() {
            lp.push(Span::styled(format!("{dot}{} {}", t.flag(), state.flags.join(", ")), t.warn()));
        }
        if let Some(d) = &state.decision {
            let style = if d == "stop" { t.bad() } else { Style::new() };
            lp.push(Span::raw(format!("{dot}check before it: ")));
            lp.push(Span::styled(d.clone(), style));
        }
    }
    if r.forced {
        lp.push(Span::styled(format!("{dot}forced past the stop (--force-round)"), t.warn()));
    }
    if !lp.is_empty() {
        lines.extend(kv(t, "Loop", lp, width));
    }
    if r.ready_overridden {
        lines.extend(kv(
            t,
            "Ready",
            vec![Span::styled(
                format!(
                    "the review said {}, but {}: the record wins",
                    ready_name(r.ready.as_deref()),
                    override_reason(r)
                ),
                t.warn(),
            )],
            width,
        ));
    }
    if !r.has_findings_list() && r.is_code_review() {
        lines.extend(kv(
            t,
            "Findings",
            vec![Span::styled("list dropped: no reliable list for this round", t.warn())],
            width,
        ));
    }
    lines
}

fn round_body(t: &Theme, pr: &Pr, show: &Detail, round: u32, width: usize) -> Text<'static> {
    let record: Option<&RoundRecord> = match show {
        Ok(Some(s)) => s.rounds.iter().find(|r| r.round == round),
        _ => None,
    };
    let mut lines = Vec::new();
    let dot = format!(" {} ", t.dot());
    let summary = pr.rounds.iter().find(|r| r.round == round);
    let approach = record.and_then(|r| r.approach.clone()).or_else(|| summary.and_then(|s| s.approach.clone()));
    let at = record.and_then(|r| r.posted_at.clone()).or_else(|| summary.and_then(|s| s.at.clone()));
    lines.push(Line::from(vec![
        Span::styled(format!("Round {round}"), t.accent().add_modifier(Modifier::BOLD)),
        Span::styled(
            format!("{dot}{}{dot}{}", short_date(at.as_deref()), approach_name(approach.as_deref())),
            t.muted(),
        ),
        Span::styled(format!("{dot}esc back"), t.muted()),
    ]));
    lines.push(Line::raw(""));
    if let (Some(r), Ok(Some(s))) = (record, show) {
        lines.extend(round_facts(t, s, r, width));
        lines.push(Line::raw(""));
    }
    match (record.and_then(|r| r.body.as_deref()), show) {
        (Some(body), _) => lines.extend(markdown::render(body, t).lines),
        (None, Ok(Some(_))) => lines.push(Line::from(Span::styled("No review body for this round.", t.muted()))),
        (None, other) => lines.extend(status_line(t, other)),
    }
    Text::from(lines)
}

/// A finding's row; `marker`: the cursor's bar, or a space.
fn finding_line(t: &Theme, f: &Finding, marker: Span<'static>, id_width: usize, width: usize) -> Line<'static> {
    let loc = match (&f.file, f.line) {
        (Some(file), Some(line)) => format!("{file}:{line}"),
        (Some(file), None) => file.clone(),
        (None, Some(line)) => format!("line {line}"),
        _ => String::new(),
    };
    let id = f.id.clone().unwrap_or_default();
    let mut since = f.first_round.map(|r| format!(" r{r}")).unwrap_or_default();
    if f.unverified {
        since = format!(" not re-checked{since}");
    }
    let loc = truncate(&loc, 40, t.ellipsis());
    // "  C F12 " + location + "  " + title + since
    let used = 4 + id_width + super::width(&loc) + 2 + since.len();
    let (title, title_style) = match f.title.as_deref().filter(|s| !s.trim().is_empty()) {
        Some(title) => (title.to_string(), Style::new()),
        // A marker leaves out a title its review does not show as is.
        None => ("(no title in the record)".to_string(), t.muted()),
    };
    let title = truncate(&title, width.saturating_sub(used), t.ellipsis());
    Line::from(vec![
        marker,
        Span::raw(" "),
        Span::styled(t.severity_symbol(f.severity), t.severity(f.severity)),
        Span::raw(" "),
        Span::styled(pad(&id, id_width, ""), t.muted()),
        Span::styled(loc, t.accent()),
        Span::raw("  "),
        Span::styled(title, title_style),
        Span::styled(since, if f.unverified { t.warn() } else { t.muted() }),
    ])
}

/// The Findings tab, and the line of the finding the cursor is on (`cursor` counts as `listed_findings` lists them).
fn findings(t: &Theme, show: &Detail, cursor: usize, focused: bool, width: usize) -> (Text<'static>, Option<usize>) {
    let Ok(Some(show)) = show else {
        return (Text::from(status_line(t, show).into_iter().collect::<Vec<_>>()), None);
    };
    let Some(latest) = show.latest_code_review() else {
        let text = if show.rounds.is_empty() {
            "No rounds yet, so no findings."
        } else {
            "No round has reviewed the code yet (the approach needs a rethink), so no findings."
        };
        return (Text::from(Line::from(Span::styled(text, t.muted()))), None);
    };
    let c = &latest.counts;
    let mut lines = vec![Line::from(vec![
        Span::styled(format!("Round {}", latest.round), t.bold()),
        Span::styled(
            format!(
                " {d} blocking {} {d} {} critical {d} {} important {d} {} minor",
                blocking_text(latest.blocking()),
                count_text(c.critical),
                count_text(c.important),
                count_text(c.minor),
                d = t.dot(),
            ),
            t.muted(),
        ),
    ])];
    if let Some(newest) = show.latest().filter(|r| r.round > latest.round) {
        lines.push(Line::from(Span::styled(
            format!(
                "Round {} reviewed the approach only (a rethink): these are round {}'s.",
                newest.round, latest.round
            ),
            t.muted(),
        )));
    }
    let unknown = latest.blocking() == Blocking::Unknown;
    if !latest.has_findings_list() {
        // A dropped list is unknown, not empty: never "no findings".
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled("No reliable findings list: this round's record dropped it.", t.warn())));
        let counts = if unknown { "Its blocker count is unknown too." } else { "The counts above are all there is." };
        lines.push(Line::from(Span::styled(counts, t.muted())));
    } else if latest.findings().is_empty() && latest.later.is_empty() {
        lines.push(Line::raw(""));
        let text = if unknown {
            Span::styled("No findings could be read, and the blocker count is unknown.", t.warn())
        } else {
            Span::styled("No findings in this round.", t.muted())
        };
        lines.push(Line::from(text));
        return (Text::from(lines), None);
    } else if unknown {
        lines.push(Line::from(Span::styled("The blocker count of this round is unknown.", t.warn())));
    }
    // The ID column fits the longest ID ("F136") and a space.
    let listed = listed_findings(latest);
    let id_width = listed.iter().map(|(_, f)| super::width(f.id.as_deref().unwrap_or_default()) + 1).max().unwrap_or(0);
    let id_width = id_width.max(4);
    let cursor = crate::app::cursor_within(cursor, listed.len());
    let mut selected = None;
    for (i, (group, f)) in listed.iter().enumerate() {
        if i == 0 || listed[i - 1].0 != *group {
            let style = match group {
                FindingGroup::Open | FindingGroup::New | FindingGroup::Later => t.bold(),
                FindingGroup::Regressed => t.bad().add_modifier(Modifier::BOLD),
                _ => t.muted().add_modifier(Modifier::BOLD),
            };
            let n = listed.iter().filter(|(g, _)| g == group).count();
            lines.push(Line::raw(""));
            lines.push(Line::from(vec![
                Span::styled(group.title().to_uppercase(), style),
                Span::styled(format!(" {n}"), t.muted()),
            ]));
        }
        let marker = if i == cursor {
            selected = Some(lines.len());
            Span::styled(t.bar(), if focused { t.accent() } else { t.muted() })
        } else {
            Span::raw(" ")
        };
        let line = finding_line(t, f, marker, id_width, width);
        lines.push(match group {
            FindingGroup::Later => line.patch_style(t.muted()),
            FindingGroup::Fixed | FindingGroup::Declined | FindingGroup::Other => line.patch_style(t.dim()),
            _ => line,
        });
    }
    (Text::from(lines), selected)
}

fn thread_lines(t: &Theme, th: &Thread, width: usize) -> Vec<Line<'static>> {
    let loc = match (&th.path, th.line) {
        (Some(p), Some(l)) => format!("{p}:{l}"),
        (Some(p), None) => p.clone(),
        _ => "(PR)".into(),
    };
    let mut head = vec![
        Span::raw("  "),
        Span::styled(loc, t.accent()),
        Span::raw("  "),
        Span::raw(th.author.clone().unwrap_or_default()),
    ];
    if let Some(n) = th.comments.filter(|n| *n > 1) {
        head.push(Span::styled(format!(" ({n} comments)"), t.muted()));
    }
    let mut out = vec![Line::from(head)];
    if let Some(body) = th.body.as_deref().and_then(|b| b.lines().find(|l| !l.trim().is_empty())) {
        out.push(Line::from(Span::styled(
            format!("    {}", truncate(body.trim(), width.saturating_sub(4), t.ellipsis())),
            t.muted(),
        )));
    }
    out
}

fn threads(t: &Theme, show: &Detail, unfolded: bool, width: usize) -> Text<'static> {
    let Ok(Some(show)) = show else {
        return Text::from(status_line(t, show).into_iter().collect::<Vec<_>>());
    };
    if show.threads.is_empty() {
        return Text::from(Line::from(Span::styled("No review threads.", t.muted())));
    }
    let mut lines = Vec::new();
    let groups = [
        ("Open", ThreadState::Open, t.bold()),
        ("Outdated, unresolved", ThreadState::Outdated, t.warn().add_modifier(Modifier::BOLD)),
        ("Resolved", ThreadState::Resolved, t.muted().add_modifier(Modifier::BOLD)),
    ];
    for (name, state, style) in groups {
        let items: Vec<&Thread> = show.threads.iter().filter(|th| th.state == state).collect();
        if items.is_empty() {
            continue;
        }
        if !lines.is_empty() {
            lines.push(Line::raw(""));
        }
        let folded = state == ThreadState::Resolved && !unfolded;
        let mut head =
            vec![Span::styled(name.to_uppercase(), style), Span::styled(format!(" {}", items.len()), t.muted())];
        if state == ThreadState::Resolved {
            let enter = t.sym("⏎", "enter");
            let hint = if folded { format!("  (folded, {enter} unfolds)") } else { format!("  ({enter} folds)") };
            head.push(Span::styled(hint, t.muted()));
        }
        lines.push(Line::from(head));
        if folded {
            continue;
        }
        for th in items {
            let mut tl = thread_lines(t, th, width);
            if state == ThreadState::Resolved {
                tl = tl.into_iter().map(|l| l.patch_style(t.dim())).collect();
            }
            lines.extend(tl);
        }
    }
    Text::from(lines)
}

/// The PR's shepherd drafts: the newest one, as the inbox shows it (`A`, `E` and `X` act on it), and how many older
/// ones wait (the inbox lists them).
fn shepherd(app: &App, pr: &Pr, width: usize) -> Text<'static> {
    let t = &app.theme;
    let drafts = app.inbox.for_pr(&pr.key);
    let mut lines = Vec::new();
    if let Some(e) = &app.inbox.error {
        lines.push(Line::from(Span::styled(format!("{} could not read the inbox: {e}", t.cross()), t.bad())));
        lines.push(Line::raw(""));
    }
    match drafts.first() {
        Some(p) => {
            if drafts.len() > 1 {
                let older = drafts.len() - 1;
                let inbox = app.keymap.hint(crate::keys::Action::Inbox, t.ascii).unwrap_or_else(|| ":inbox".into());
                lines.push(Line::from(Span::styled(
                    format!("The newest of {} drafts; {inbox} lists the {older} older.", drafts.len()),
                    t.warn(),
                )));
                lines.push(Line::raw(""));
            }
            lines.extend(super::inbox::draft_text(app, p, width, false).lines);
        }
        None if app.inbox.data.is_none() && app.inbox.error.is_none() => {
            lines.push(Line::from(Span::styled(format!("Reading the shepherd's drafts{}", t.ellipsis()), t.muted())));
        }
        None => {
            lines.push(Line::raw("No shepherd draft waits for this PR."));
            if pr.shepherd_pending > 0 {
                let n = pr.shepherd_pending;
                lines.push(Line::from(Span::styled(
                    format!("The status counts {n} pending: the inbox read before it, or after an approve or reject."),
                    t.muted(),
                )));
            }
            let run = match app.keymap.hint(crate::keys::Action::Shepherd, t.ascii) {
                Some(k) => format!("{k} runs the shepherd on it: it drafts the next move when the PR needs one."),
                None => "gh pr-review shepherd --pr <URL> drafts the next move when the PR needs one.".into(),
            };
            lines.push(Line::from(Span::styled(run, t.muted())));
        }
    }
    if pr.label == Label::Superseded || pr.superseded_by.is_some() {
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled(
            "This PR is superseded: a later shepherd may propose closing it.",
            t.muted(),
        )));
    }
    Text::from(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn titles_use_both_rows_before_truncating() {
        assert_eq!(title_lines("Short title", 12, "…"), ["Short title", ""]);
        assert_eq!(title_lines("Route edge documents", 10, "…"), ["Route edge", "documents"]);
        assert_eq!(title_lines("Route edge documents through workers", 10, "…"), ["Route edge", "documents…"]);
        assert_eq!(title_lines("Route edge documents through workers", 10, "~"), ["Route edge", "documents~"]);
        assert_eq!(title_lines("abcdefghijklm", 8, "…"), ["abcdefgh", "ijklm"]);
        assert_eq!(title_lines("Fix abcdefghi", 7, "…"), ["Fix abc", "defghi"]);
        assert_eq!(title_lines("更新👩‍💻界面", 6, "…"), ["更新👩‍💻", "界面"]);
        assert_eq!(title_lines("Route\n\t edge\x1b documents", 10, "…"), ["Route edge", "documents"]);
    }

    fn overview_text(status: &str) -> Vec<String> {
        overview_with_detail(status, &Ok(None))
    }

    fn overview_with_detail(status: &str, show: &Detail) -> Vec<String> {
        use crate::config::Config;
        use crate::keys::Keymap;
        use crate::theme::{Mode, Theme};
        let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
        app.set_status(crate::model::parse_status(status).unwrap());
        let pr = &app.status.as_ref().unwrap().prs[0];
        let text = overview(&app, pr, show, 100);
        text.lines.iter().map(|l| l.spans.iter().map(|s| s.content.to_string()).collect()).collect()
    }

    #[test]
    fn overview_takes_the_detail_label_and_keeps_the_lists_relationship_and_ignored_flag() {
        let status = |label: &str| {
            format!(
                r#"{{"schema":1,"prs":[{{"key":"h/o/r#1","label":"{label}","superseded_by":"h/o/r#2",
                "flags":["approach-stuck","ignored"],"rounds":[{{"round":1,"blocking":3}}]}}]}}"#
            )
        };
        let show = crate::model::parse_show(
            r#"{"schema":1,"key":"h/o/r#1",
            "decision":{"label":"ready","flags":["too-big"]},
            "rounds":[{"round":1,"counts":{"open_blocking":3}},{"round":2,"counts":{"open_blocking":0}}]}"#,
        )
        .unwrap();
        let detail = Ok(Some(Rc::new(show)));
        for (label, expected) in [("early", "Ready"), ("stale", "Stale"), ("superseded", "Superseded")] {
            let lines = overview_with_detail(&status(label), &detail);
            assert!(lines[0].contains(&format!("{expected} · 2 rounds · blocking 3 → 0")), "{lines:?}");
            assert!(lines.iter().any(|l| l.starts_with("Replaced") && l.ends_with("by #2")), "{lines:?}");
            let flags = lines.iter().find(|l| l.starts_with("Flags")).unwrap();
            assert!(flags.ends_with("too-big · ignored"), "{flags}");
        }
    }

    /// The Next line is the CLI's `loop_check.suggestion`, never one the dashboard makes up from the label and flags.
    #[test]
    fn next_is_the_clis_suggestion_only() {
        let pr = |check: &str| {
            format!(
                r#"{{"schema":1,"prs":[{{"key":"h/o/r#1","label":"churning","flags":["too-big"],
                "rounds":[{{"round":1,"blocking":3}}],"loop_check":{check}}}]}}"#
            )
        };
        let next = |lines: Vec<String>| lines.into_iter().filter(|l| l.starts_with("Next")).collect::<Vec<_>>();
        for check in [r#"{"label":"churning","decision":"run","suggestion":null}"#, r#"{"label":"churning"}"#, "null"] {
            assert_eq!(next(overview_text(&pr(check))), Vec::<String>::new(), "{check}");
        }
        let given = r#"{"label":"churning","decision":"run","suggestion":"Talk it over"}"#;
        assert_eq!(next(overview_text(&pr(given))), ["Next      Talk it over"]);
    }

    /// A size count the CLI could not read (`null`) is `?`, never 0.
    #[test]
    fn unknown_size_counts_are_question_marks() {
        let size = |json: &str| {
            let status = format!(r#"{{"schema":1,"prs":[{{"key":"h/o/r#1","size":{json}}}]}}"#);
            overview_text(&status).into_iter().filter(|l| l.starts_with("Size")).collect::<Vec<_>>()
        };
        assert_eq!(size(r#"{"additions":null,"deletions":2,"files":null}"#), ["Size      +? -2 · ? files"]);
        assert_eq!(size(r#"{"additions":1200,"deletions":0,"files":7}"#), ["Size      +1,200 -0 · 7 files"]);
    }

    /// The Rounds table of a detail loaded without rounds lists none: the list's cached summaries do not come back.
    #[test]
    fn an_empty_detail_has_an_empty_rounds_table() {
        use crate::config::Config;
        use crate::keys::Keymap;
        use crate::theme::{Mode, Theme};
        let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
        let status = r#"{"schema":1,"prs":[{"key":"h/o/r#1","rounds":[{"round":1,"blocking":2,"approach":"sound"}]}]}"#;
        app.set_status(crate::model::parse_status(status).unwrap());
        let pr = app.status.as_ref().unwrap().prs[0].clone();
        let lines = |show: &Detail| -> Vec<String> {
            let text = rounds_table(&app, &pr, show, false, 100);
            text.lines.iter().map(|l| l.spans.iter().map(|s| s.content.to_string()).collect()).collect()
        };
        let empty = crate::model::parse_show(r#"{"schema":1,"key":"h/o/r#1","rounds":[]}"#).unwrap();
        assert_eq!(lines(&Ok(Some(Rc::new(empty)))), ["No gh-pr-review rounds on this PR yet."]);
        // Loading: the list's summary of round 1.
        assert!(lines(&Ok(None)).iter().any(|l| l.contains("Sound")));
    }

    #[test]
    fn approach_trend_compresses_runs() {
        let a = [Some("questionable"), Some("questionable"), Some("rethink"), Some("questionable")];
        assert_eq!(approach_trend(&a, "→", "×"), "Questionable ×2 → Rethink → Questionable");
        assert_eq!(approach_trend(&[None], "->", "x"), "-");
    }

    #[test]
    fn wraps_values_by_words() {
        let lines = wrap_spans(vec![Span::raw("settle the approach before the next round")], 20);
        let text: Vec<String> = lines.iter().map(|l| l.iter().map(|s| s.content.to_string()).collect()).collect();
        assert_eq!(text, vec!["settle the approach", "before the next", "round"]);
    }

    #[test]
    fn commits_since_null_is_unknown_after_round_1() {
        // show --json: null for the first round (nothing before it), and for a later one it can't tell (a force-push).
        assert_eq!(commits_text(0, None), "");
        assert_eq!(commits_text(1, None), "?");
        assert_eq!(commits_text(1, Some(0)), "0");
        assert_eq!(commits_text(2, Some(4)), "4");
    }

    #[test]
    fn numbers_and_dates() {
        assert_eq!(thousands(4512), "4,512");
        assert_eq!(thousands(215), "215");
        assert_eq!(thousands(1_000_000), "1,000,000");
        assert_eq!(short_date(Some("2026-11-24T08:37:12Z")), "11-24 08:37");
        assert_eq!(short_date(Some("2026-11-2é08:37:12Z")), "2026-11-2é08:37:12Z");
        assert_eq!(short_date(Some("soon")), "soon");
    }

    #[test]
    fn an_override_names_a_critical_only_when_the_record_counts_one() {
        use crate::model::Counts;
        let rec = |critical, open_blocking| RoundRecord {
            counts: Counts { critical, open_blocking, ..Counts::default() },
            ..RoundRecord::default()
        };
        assert_eq!(override_reason(&rec(Some(1), Some(3))), "a Critical finding is open");
        assert_eq!(override_reason(&rec(Some(2), Some(2))), "2 Critical findings are open");
        // Posted when any open blocker overrode a yes: 0 Critical, 1 Important.
        assert_eq!(override_reason(&rec(Some(0), Some(1))), "a blocking finding was open");
        assert_eq!(override_reason(&rec(None, Some(4))), "4 blocking findings were open");
        assert_eq!(override_reason(&rec(None, None)), "blocking findings were open");
    }
}
