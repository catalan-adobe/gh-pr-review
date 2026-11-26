//! The detail pane: a title, the tabs, and the selected tab's content.

use super::list::link_ref;
use super::markdown;
use super::{pad, truncate};
use crate::app::{App, ShowState, Tab};
use crate::keys::Focus;
use crate::model::{Finding, FindingStatus, Label, Pr, RoundRecord, Show, Thread, ThreadState, Who, age, parse_time};
use crate::theme::Theme;
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Paragraph, Wrap};

const KEY_WIDTH: usize = 10;

pub fn render(frame: &mut Frame, app: &mut App, area: Rect) {
    if area.height < 3 || area.width < 10 {
        return;
    }
    let t = app.theme.clone();
    let Some(pr) = app.selected_pr().cloned() else {
        let msg = if app.status.is_none() { "" } else { "No PR selected." };
        frame.render_widget(Paragraph::new(Span::styled(msg, t.muted())), area);
        return;
    };
    let focused = app.focus == Focus::Detail;

    // Title: owner/repo#N and the title.
    let r = pr.pr_ref();
    let reference = r.full();
    let title = Line::from(vec![
        Span::styled(reference.clone(), t.bold()),
        Span::raw("  "),
        Span::raw(truncate(&pr.title, (area.width as usize).saturating_sub(reference.len() + 2), t.ellipsis())),
    ]);
    frame.render_widget(Paragraph::new(title), Rect { height: 1, ..area });

    // Tabs.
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
    frame.render_widget(Paragraph::new(Line::from(tabs)), Rect { y: area.y + 1, height: 1, ..area });

    let body = Rect { y: area.y + 3, height: area.height.saturating_sub(3), ..area };
    let show = match app.selected_show() {
        Some(ShowState::Loaded(s)) => Ok(Some(s.as_ref().clone())),
        Some(ShowState::Failed(e)) => Err(e.clone()),
        Some(ShowState::Loading) | None => Ok(None),
    };
    let width = body.width as usize;

    let (text, wrap): (Text<'static>, bool) = match app.tab {
        Tab::Overview => (overview(app, &pr, &show, width), true),
        Tab::Rounds => match app.detail.round_view {
            Some(round) => (round_body(&t, &pr, &show, round), true),
            None => {
                let text = rounds_table(app, &pr, &show, focused, width);
                // Keep the cursor row in view (3 lines of heading above the rows).
                let need = (app.detail.cursor as u16 + 3).saturating_sub(body.height.saturating_sub(1));
                app.detail.scroll = need;
                (text, false)
            }
        },
        Tab::Findings => (findings(&t, &show, width), false),
        Tab::Threads => (threads(&t, &show, app.detail.threads_unfolded, width), false),
        Tab::Shepherd => (shepherd(&t, &pr), true),
    };

    let mut para = Paragraph::new(text);
    if wrap {
        para = para.wrap(Wrap { trim: false });
    }
    let content_height = para.line_count(body.width) as u16;
    app.detail.content_height = content_height;
    app.detail.view_height = body.height;
    let max = content_height.saturating_sub(body.height);
    if app.detail.scroll > max {
        app.detail.scroll = max;
    }
    frame.render_widget(para.scroll((app.detail.scroll, 0)), body);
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
fn kv(theme: &Theme, key: &str, value: Vec<Span<'static>>, width: usize) -> Vec<Line<'static>> {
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

fn status_line(theme: &Theme, show: &Result<Option<Show>, String>) -> Option<Line<'static>> {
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

fn turn_text(pr: &Pr) -> String {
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

fn overview(app: &App, pr: &Pr, show: &Result<Option<Show>, String>, width: usize) -> Text<'static> {
    let t = &app.theme;
    let dot = format!(" {} ", t.dot());
    let mut lines = Vec::new();

    let series = pr.blocking_series();
    let counted: Vec<u32> = series.iter().flatten().copied().collect();
    let mut loop_spans = vec![
        Span::styled(format!("{} {}", t.label_symbol(pr.label), pr.label.name()), t.label(pr.label)),
        Span::raw(format!("{dot}{} round{}", pr.rounds.len(), if pr.rounds.len() == 1 { "" } else { "s" })),
    ];
    match (counted.first(), counted.last()) {
        (Some(first), Some(last)) if counted.len() > 1 => {
            loop_spans.push(Span::raw(format!("{dot}blocking {first} {} {last}", t.arrow())))
        }
        (Some(only), _) => loop_spans.push(Span::raw(format!("{dot}blocking {only}"))),
        _ => {}
    }
    lines.extend(kv(t, "Loop", loop_spans, width));
    if !pr.flags.is_empty() {
        let flags: Vec<String> = pr.flags.to_vec();
        lines.extend(kv(t, "Flags", vec![Span::styled(format!("{} {}", t.flag(), flags.join(&dot)), t.warn())], width));
    }
    if !pr.rounds.is_empty() {
        let approaches: Vec<Option<&str>> = pr.rounds.iter().map(|r| r.approach.as_deref()).collect();
        lines.extend(kv(
            t,
            "Approach",
            vec![Span::raw(approach_trend(&approaches, t.arrow(), t.sym("×", "x")))],
            width,
        ));
    }
    let turn_style = if pr.turn.who == Who::Me { t.accent() } else { Style::new() };
    lines.extend(kv(t, "Turn", vec![Span::styled(turn_text(pr), turn_style)], width));
    if let Some(s) = pr.label.suggestion(&pr.flags) {
        lines.extend(kv(t, "Next", vec![Span::raw(s.to_string())], width));
    }
    if let Some(lc) = &pr.loop_check {
        let mut v = Vec::new();
        if let Some(d) = &lc.decision {
            let style = if d == "stop" { t.bad().add_modifier(Modifier::BOLD) } else { t.warn() };
            v.push(Span::styled(d.clone(), style));
        }
        if let Some(diag) = &lc.diagnosis {
            v.push(Span::raw(format!("{}{diag}", if v.is_empty() { "" } else { ": " })));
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
    lines.push(Line::raw(""));

    let mut size = Vec::new();
    if let Some(s) = &pr.size {
        size.push(Span::styled(format!("+{}", thousands(s.additions)), t.good()));
        size.push(Span::raw(" "));
        size.push(Span::styled(format!("-{}", thousands(s.deletions)), t.bad()));
        size.push(Span::raw(format!("{dot}{} files", s.files)));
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

/// One table row of the Rounds tab, from the full record or the list summary.
struct RoundRow {
    round: u32,
    at: Option<String>,
    head: Option<String>,
    commits_since: Option<u32>,
    approach: Option<String>,
    ready: Option<String>,
    counts: [Option<u32>; 4],
    source: Option<String>,
}

fn round_rows(pr: &Pr, show: &Result<Option<Show>, String>) -> Vec<RoundRow> {
    if let Ok(Some(s)) = show
        && !s.rounds.is_empty()
    {
        return s
            .rounds
            .iter()
            .map(|r| RoundRow {
                round: r.round,
                at: r.posted_at.clone(),
                head: r.head_sha.clone(),
                commits_since: r.commits_since,
                approach: r.approach.clone(),
                ready: r.ready.clone(),
                counts: [r.critical, r.important, r.minor, r.blocking],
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
            commits_since: None,
            approach: r.approach.clone(),
            ready: r.ready.clone(),
            counts: [r.critical, r.important, r.minor, r.blocking],
            source: r.source.clone(),
        })
        .collect()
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

fn rounds_table(
    app: &App,
    pr: &Pr,
    show: &Result<Option<Show>, String>,
    focused: bool,
    _width: usize,
) -> Text<'static> {
    let t = &app.theme;
    let rows = round_rows(pr, show);
    let mut lines = Vec::new();
    if rows.is_empty() {
        lines.push(Line::from(Span::styled("No gh-pr-review rounds on this PR yet.", t.muted())));
        lines.extend(status_line(t, show).filter(|_| show.is_err()));
        return Text::from(lines);
    }
    lines.push(Line::from(Span::styled(
        "   # Date        Commit  +c Approach     Ready       C  I  M Blk Source",
        t.muted().add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::raw(""));
    let blocking: Vec<u32> = rows.iter().filter_map(|r| r.counts[3]).collect();
    let max_blocking = blocking.iter().copied().max().unwrap_or(0);
    for (i, r) in rows.iter().enumerate() {
        let selected = i == app.detail.cursor;
        let rethink = r.approach.as_deref() == Some("rethink");
        let cell = |v: Option<u32>| {
            if rethink { "-".to_string() } else { v.map_or("-".into(), |n| n.to_string()) }
        };
        let marker =
            if selected { Span::styled(t.bar(), if focused { t.accent() } else { t.muted() }) } else { Span::raw(" ") };
        let approach_style = match r.approach.as_deref() {
            Some("rethink") => t.bad(),
            Some("questionable") => t.warn(),
            Some("sound") => t.good(),
            _ => t.muted(),
        };
        let ready_style = match r.ready.as_deref() {
            Some("yes") => t.good(),
            Some("yes-with-fixes") => t.accent(),
            _ => Style::new(),
        };
        let blk = r.counts[3];
        let blk_style = match blk {
            _ if rethink => t.muted(),
            Some(0) => t.good(),
            Some(b) if b == max_blocking && b > 0 => t.bad().add_modifier(Modifier::BOLD),
            _ => Style::new(),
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
            Span::raw(format!(" {:>2} ", r.commits_since.map_or("".into(), |c| c.to_string()))),
            Span::styled(pad(&approach_name(r.approach.as_deref()), 12, ""), approach_style),
            Span::raw(" "),
            Span::styled(pad(ready_name(r.ready.as_deref()), 10, ""), ready_style),
            Span::raw(format!(" {:>2} {:>2} {:>2} ", cell(r.counts[0]), cell(r.counts[1]), cell(r.counts[2]))),
            Span::styled(format!("{:>3}", cell(blk)), blk_style),
            Span::raw(" "),
            Span::styled(r.source.clone().unwrap_or_default(), t.muted()),
        ]));
    }
    lines.push(Line::raw(""));
    let hint = if matches!(show, Ok(Some(_))) {
        let key = app.keymap.hint(crate::keys::Action::Open, t.ascii).unwrap_or_else(|| "enter".into());
        Line::from(vec![Span::styled(key, t.accent()), Span::styled(" shows the round's review", t.muted())])
    } else {
        status_line(t, show).unwrap_or_default()
    };
    lines.push(hint);
    Text::from(lines)
}

fn round_body(t: &Theme, pr: &Pr, show: &Result<Option<Show>, String>, round: u32) -> Text<'static> {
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
    match (record.and_then(|r| r.body.as_deref()), show) {
        (Some(body), _) => lines.extend(markdown::render(body, t).lines),
        (None, Ok(Some(_))) => lines.push(Line::from(Span::styled("No review body for this round.", t.muted()))),
        (None, other) => lines.extend(status_line(t, other)),
    }
    Text::from(lines)
}

fn finding_line(t: &Theme, f: &Finding, width: usize) -> Line<'static> {
    let loc = match (&f.file, f.line) {
        (Some(file), Some(line)) => format!("{file}:{line}"),
        (Some(file), None) => file.clone(),
        _ => String::new(),
    };
    let id = f.id.clone().unwrap_or_default();
    let since = f.first_round.map(|r| format!(" r{r}")).unwrap_or_default();
    let loc = truncate(&loc, 40, t.ellipsis());
    // "  C F12 " + location + "  " + title + since
    let used = 8 + super::width(&loc) + 2 + since.len();
    let title = truncate(&f.title, width.saturating_sub(used), t.ellipsis());
    Line::from(vec![
        Span::raw("  "),
        Span::styled(t.severity_symbol(f.severity), t.severity(f.severity)),
        Span::raw(" "),
        Span::styled(pad(&id, 4, ""), t.muted()),
        Span::styled(loc, t.accent()),
        Span::raw("  "),
        Span::raw(title),
        Span::styled(since, t.muted()),
    ])
}

fn findings(t: &Theme, show: &Result<Option<Show>, String>, width: usize) -> Text<'static> {
    let Ok(Some(show)) = show else {
        return Text::from(status_line(t, show).into_iter().collect::<Vec<_>>());
    };
    let Some(latest) = show.latest() else {
        return Text::from(Line::from(Span::styled("No rounds yet, so no findings.", t.muted())));
    };
    let mut lines = vec![Line::from(vec![
        Span::styled(format!("Round {}", latest.round), t.bold()),
        Span::styled(
            format!(
                " {} {} critical {} {} important {} {} minor",
                t.dot(),
                latest.critical.map_or("-".into(), |n| n.to_string()),
                t.dot(),
                latest.important.map_or("-".into(), |n| n.to_string()),
                t.dot(),
                latest.minor.map_or("-".into(), |n| n.to_string()),
            ),
            t.muted(),
        ),
    ])];
    if latest.findings.is_empty() && latest.later.is_empty() {
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled(
            format!(
                "This round has counts only (source: {}): no findings to list.",
                latest.source.as_deref().unwrap_or("unknown")
            ),
            t.muted(),
        )));
        return Text::from(lines);
    }
    let groups: [(&str, FindingStatus, Style); 3] = [
        ("Open", FindingStatus::Open, t.bold()),
        ("New", FindingStatus::New, t.bold()),
        ("Regressed", FindingStatus::Regressed, t.bad().add_modifier(Modifier::BOLD)),
    ];
    let emit = |lines: &mut Vec<Line<'static>>, name: &str, style: Style, items: Vec<Line<'static>>| {
        if items.is_empty() {
            return;
        }
        lines.push(Line::raw(""));
        lines.push(Line::from(vec![
            Span::styled(name.to_uppercase(), style),
            Span::styled(format!(" {}", items.len()), t.muted()),
        ]));
        lines.extend(items);
    };
    let mut sorted: Vec<&Finding> = latest.findings.iter().collect();
    sorted.sort_by_key(|f| f.severity);
    for (name, status, style) in groups {
        let items = sorted.iter().filter(|f| f.status == status).map(|f| finding_line(t, f, width)).collect();
        emit(&mut lines, name, style, items);
    }
    let later: Vec<Line<'static>> = latest
        .later
        .iter()
        .map(|l| {
            let f = Finding {
                id: l.id.clone(),
                file: l.file.clone(),
                line: l.line,
                title: l.title.clone(),
                ..Finding::default()
            };
            finding_line(t, &f, width).patch_style(t.muted())
        })
        .collect();
    emit(&mut lines, "Later", t.bold(), later);
    for (name, status) in [("Fixed", FindingStatus::Fixed), ("Declined", FindingStatus::Declined)] {
        let items = sorted
            .iter()
            .filter(|f| f.status == status)
            .map(|f| finding_line(t, f, width).patch_style(t.dim()))
            .collect();
        emit(&mut lines, name, t.muted().add_modifier(Modifier::BOLD), items);
    }
    Text::from(lines)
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

fn threads(t: &Theme, show: &Result<Option<Show>, String>, unfolded: bool, width: usize) -> Text<'static> {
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

fn shepherd(t: &Theme, pr: &Pr) -> Text<'static> {
    let n = pr.shepherd_pending;
    let first = if n == 0 {
        Line::from(Span::raw("No shepherd drafts pending for this PR."))
    } else {
        Line::from(vec![
            Span::styled(n.to_string(), t.accent().add_modifier(Modifier::BOLD)),
            Span::raw(format!(" shepherd draft{} pending for this PR.", if n == 1 { "" } else { "s" })),
        ])
    };
    let mut lines = vec![first, Line::raw("")];
    lines.push(Line::from(Span::styled(
        "Drafts come with the shepherd: reading, approving (A), editing (E) and rejecting (X) them \
         arrives in a later version of the dashboard. Until then: gh pr-review shepherd inbox.",
        t.muted(),
    )));
    if pr.label == Label::Superseded || pr.superseded_by.is_some() {
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled("This PR is superseded: the shepherd may propose closing it.", t.muted())));
    }
    Text::from(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn numbers_and_dates() {
        assert_eq!(thousands(4512), "4,512");
        assert_eq!(thousands(215), "215");
        assert_eq!(thousands(1_000_000), "1,000,000");
        assert_eq!(short_date(Some("2026-11-24T08:37:12Z")), "11-24 08:37");
        assert_eq!(short_date(Some("2026-11-2é08:37:12Z")), "2026-11-2é08:37:12Z");
        assert_eq!(short_date(Some("soon")), "soon");
    }
}
