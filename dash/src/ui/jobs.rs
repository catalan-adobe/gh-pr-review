//! Jobs on screen: the Jobs view, a job's log, the `r`/`p`/`K`/`q` dialogs and the toasts.

use super::{Lines, pad, truncate};
use crate::app::App;
use crate::jobs::{Job, JobKind, JobState, Level};
use crate::jobs_app::{Dialog, Launch, shell_line};
use crate::model::{MergeCheck, PrRef};
use crate::theme::Theme;
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Wrap};

/// `12s`, `4m 05s`, `1h 07m`.
pub fn duration(secs: i64) -> String {
    let s = secs.max(0);
    match s {
        0..60 => format!("{s}s"),
        60..3600 => format!("{}m {:02}s", s / 60, s % 60),
        _ => format!("{}h {:02}m", s / 3600, (s % 3600) / 60),
    }
}

pub fn state_style(t: &Theme, state: JobState) -> Style {
    match state {
        JobState::Running => t.accent(),
        JobState::Queued => t.muted(),
        JobState::Done => t.good(),
        JobState::LoopStop | JobState::NothingNew | JobState::NotMergeable | JobState::Stopped => t.warn(),
        JobState::Failed(_) | JobState::Lost => t.bad(),
    }
}

/// A symbol per state, so that meaning does not depend on color.
fn state_symbol(t: &Theme, state: JobState) -> &'static str {
    match state {
        JobState::Running => t.spinner(),
        JobState::Queued => t.sym("◌", "."),
        JobState::Done => t.sym("✓", "+"),
        JobState::LoopStop | JobState::NothingNew | JobState::NotMergeable | JobState::Stopped => t.sym("■", "#"),
        JobState::Failed(_) | JobState::Lost => t.cross(),
    }
}

/// `round running · 4m 05s · reading the diff`: a PR's job, for the Overview.
pub fn job_summary(app: &App, job: &Job) -> Vec<Span<'static>> {
    let t = &app.theme;
    let dot = format!(" {} ", t.dot());
    let mut spans = vec![Span::styled(
        format!("{} {} {}", state_symbol(t, job.state), job.record.kind.name(), job.state.title()),
        state_style(t, job.state),
    )];
    if job.state == JobState::Running {
        spans.push(Span::raw(format!("{dot}{}", duration(job.duration(app.now)))));
        if let Some(line) = &job.last_line {
            spans.push(Span::styled(format!("{dot}{}", line.trim()), t.muted()));
        }
    }
    spans
}

/// The Jobs view: running, queued, then finished.
pub fn render_jobs(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let order = app.jobs.view_order();
    if order.is_empty() {
        let text = if app.jobs_enabled() {
            " No jobs. r runs a round on the selected PR, p previews one."
        } else {
            " No jobs: they need the CLI (not --fixtures)."
        };
        frame.render_widget(Paragraph::new(Span::styled(text, t.muted())), area);
        return;
    }
    app.jobs_selected = app.jobs_selected.min(order.len() - 1);
    let (running, queued) = (app.jobs.running(), app.jobs.queued());
    let finished = order.len() - running - queued;
    let head = format!("  JOBS  {running} running {} {queued} queued {} {finished} finished", t.dot(), t.dot());
    let mut lines = vec![Line::from(Span::styled(head, t.accent().add_modifier(Modifier::BOLD)))];
    let w = area.width as usize;
    // Kind, PR, started, duration, state, then the last log line or the account.
    let (kind_w, pr_w, start_w, dur_w, state_w) = (9, 18, 9, 9, 27);
    lines.push(Line::from(Span::styled(
        format!(
            "    {}{}{}{}{}",
            pad("KIND", kind_w, ""),
            pad("PR", pr_w, ""),
            pad("STARTED", start_w, ""),
            pad("TIME", dur_w, ""),
            pad("STATE", state_w, "")
        ),
        t.muted(),
    )));
    let rows = (area.height as usize).saturating_sub(2);
    let offset = app.jobs_selected.saturating_sub(rows.saturating_sub(1));
    for (pos, i) in order.iter().enumerate().skip(offset).take(rows) {
        let job = &app.jobs.jobs[*i];
        let selected = pos == app.jobs_selected;
        let started = if job.state == JobState::Queued {
            "-".to_string()
        } else {
            format!("{} ago", crate::model::age(app.now - job.record.started_at))
        };
        let dur = if job.state == JobState::Queued { "-".to_string() } else { duration(job.duration(app.now)) };
        let mut spans = vec![
            if selected { Span::styled(t.bar(), t.accent()) } else { Span::raw(" ") },
            Span::raw(" "),
            Span::styled(format!("{} ", state_symbol(&t, job.state)), state_style(&t, job.state)),
            Span::raw(pad(job.record.kind.name(), kind_w, "")),
            Span::styled(
                pad(&PrRef::parse(&job.record.pr).short(), pr_w, t.ellipsis()),
                if selected { t.bold() } else { Style::new() },
            ),
            Span::styled(pad(&started, start_w, ""), t.muted()),
            Span::raw(pad(&dur, dur_w, "")),
            Span::styled(pad(&job.state.title(), state_w, t.ellipsis()), state_style(&t, job.state)),
        ];
        let used: usize = spans.iter().map(Span::width).sum();
        let note = match (&job.last_line, job.state) {
            (Some(l), JobState::Running) => l.trim().to_string(),
            _ => job.record.account.as_ref().map(|a| format!("as {a}")).unwrap_or_default(),
        };
        let room = w.saturating_sub(used + 1);
        if room >= 8 {
            spans.push(Span::styled(truncate(&note, room, t.ellipsis()), t.muted()));
        }
        lines.push(Line::from(spans));
    }
    frame.render_widget(Paragraph::new(lines), area);
}

/// A job's log, full screen: its title line, then the log from `scroll`.
pub fn render_log(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let Some(log) = app.log.as_mut() else { return };
    let job = app.jobs.get(&log.id);
    let title = match job {
        Some(j) => format!(
            "  {} of {} {} {} {} {}",
            j.record.kind.name(),
            PrRef::parse(&j.record.pr).short(),
            t.dot(),
            j.state.title(),
            t.dot(),
            duration(j.duration(app.now))
        ),
        None => format!("  {}", log.id),
    };
    let follow = if log.follow { "following" } else { "not following" };
    let head = Line::from(vec![
        Span::styled(title, t.accent().add_modifier(Modifier::BOLD)),
        Span::styled(format!(" {} {follow}", t.dot()), t.muted()),
    ]);
    frame.render_widget(Paragraph::new(head), Rect { height: 1, ..area });
    if let Some(argv) = job.map(|j| shell_line(&j.record.argv)) {
        let cmd = Span::styled(format!("  $ {}", truncate(&argv, area.width as usize - 4, t.ellipsis())), t.muted());
        frame.render_widget(Paragraph::new(cmd), Rect { y: area.y + 1, height: 1, ..area });
    }
    let body = Rect {
        x: area.x + 2,
        y: area.y + 3,
        width: area.width.saturating_sub(3),
        height: area.height.saturating_sub(3),
    };
    // Long lines wrap: the log scrolls by screen rows.
    let rows: Vec<String> = log.lines.iter().flat_map(|l| wrap_rows(l, body.width as usize)).collect();
    log.rows = rows.len();
    log.view_height = body.height as usize;
    if log.follow {
        log.scroll = log.max_scroll();
    }
    log.scroll = log.scroll.min(log.max_scroll());
    let lines: Vec<Line> = if log.lines.is_empty() {
        vec![Line::from(Span::styled("The log is empty so far.", t.muted()))]
    } else {
        rows.into_iter().skip(log.scroll).take(body.height as usize).map(Line::raw).collect()
    };
    frame.render_widget(Paragraph::new(lines), body);
}

/// A line cut into rows of `width` columns at most (characters whole); an empty line is one empty row.
pub fn wrap_rows(line: &str, width: usize) -> Vec<String> {
    let width = width.max(1);
    let mut rows = vec![String::new()];
    let mut w = 0;
    for c in line.chars() {
        let cw = unicode_width::UnicodeWidthChar::width(c).unwrap_or(0);
        if w + cw > width && w > 0 {
            rows.push(String::new());
            w = 0;
        }
        rows.last_mut().expect("a row").push(c);
        w += cw;
    }
    rows
}

fn popup(area: Rect, w: u16, h: u16) -> Rect {
    let w = w.min(area.width.saturating_sub(2));
    let h = h.min(area.height.saturating_sub(2));
    Rect::new(area.x + (area.width - w) / 2, area.y + (area.height - h) / 2, w, h)
}

/// A dialog over the screen: its text, which scrolls, then its buttons, which always show. A line under the text
/// says when there is more of it.
pub fn render_dialog(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let t = &t;
    let Some(dialog) = &app.dialog else { return };
    let w = area.width.saturating_sub(4).min(96);
    let inner = w.saturating_sub(4) as usize;
    let (title, lines) = match dialog {
        Dialog::Checking { kind, key, .. } => (
            format!(
                " {} {} ",
                if kind.name() == "round" { "Round on" } else { "Preview of" },
                PrRef::parse(key).short()
            ),
            vec![Line::from(Span::styled(format!("Running the loop check{}", t.ellipsis()), t.muted()))],
        ),
        Dialog::Launch(l) => launch_lines(app, l, inner),
        Dialog::ReadingPreview { .. } => (
            " Saved review preview ".into(),
            vec![Line::from(Span::styled(format!("Reading the saved review{}", t.ellipsis()), t.muted()))],
        ),
        Dialog::PostPreview { key, preview, .. } => {
            let pr = PrRef::parse(key);
            let mut lines = vec![
                Line::from(Span::styled("Not posted. Confirm to post this saved review on GitHub.", t.warn())),
                Line::raw(format!("PR: {}", pr.full())),
                Line::raw(format!("As: {} on {}  ·  Review type: {}", preview.account, pr.host, preview.decision)),
                Line::raw(format!("Reviewed commit: {}", preview.head)),
                Line::from(Span::styled("This posts the review only; it does not file follow-up issues.", t.muted())),
                Line::raw(""),
            ];
            lines.extend(preview.body.lines().filter(|line| *line != "<!-- gh-pr-review:code-review -->").map(
                |line| {
                    // This is review text, not a terminal log: don't let a carriage return or escape sequence
                    // hide text that would still be in the posted body.
                    let mut text = String::new();
                    for c in line.chars() {
                        match c {
                            '\t' => text.push_str("    "),
                            c if c.is_control() => text.extend(c.escape_default()),
                            c => text.push(c),
                        }
                    }
                    Line::raw(text)
                },
            ));
            (" Saved review preview ".into(), lines)
        }
        Dialog::StopJob { id, queued, note, .. } => {
            let job = app.jobs.get(id);
            let what = job.map_or("the job".to_string(), |j| {
                format!("the {} of {}", j.record.kind.name(), PrRef::parse(&j.record.pr).short())
            });
            let mut v = Vec::new();
            if let Some(note) = note {
                v.push(Line::from(Span::styled(note.clone(), t.warn())));
            }
            if *queued {
                v.push(Line::raw(format!("Take {what} off the queue?")));
                v.push(Line::from(Span::styled("It has not started: it never will.", t.muted())));
                (" Remove the job ".into(), v)
            } else {
                v.push(Line::raw(format!("Stop {what}?")));
                v.push(Line::from(Span::styled(
                    "Its process group gets SIGTERM, then SIGKILL. A round that has not posted yet posts nothing.",
                    t.muted(),
                )));
                (" Stop the job ".into(), v)
            }
        }
        Dialog::Quit { .. } => {
            let running = app.jobs.jobs.iter().filter(|j| j.state == JobState::Running && !j.record.external).count();
            let (queued, stopping) = (app.jobs.queued(), app.stopping());
            let plural = |n: usize| if n == 1 { "" } else { "s" };
            let mut v = Vec::new();
            let left = running.saturating_sub(stopping);
            if left > 0 {
                v.push(Line::raw(format!(
                    "{left} job{} running. {} on in {} own session, and {} end shows on the next start.",
                    plural(left),
                    if left == 1 { "It goes" } else { "They go" },
                    if left == 1 { "its" } else { "their" },
                    if left == 1 { "its" } else { "each one's" },
                )));
            }
            if stopping > 0 {
                v.push(Line::raw(format!(
                    "{stopping} job{} being stopped: quitting finishes {} (at most 5 s).",
                    plural(stopping),
                    if stopping == 1 { "that stop" } else { "those stops" }
                )));
            }
            if queued > 0 {
                v.push(Line::from(Span::styled(
                    format!("{queued} queued job{} will not start.", plural(queued)),
                    t.warn(),
                )));
            }
            (" Quit ".into(), v)
        }
        Dialog::Working { title, text, .. } => (title.clone(), vec![Line::from(Span::styled(text.clone(), t.muted()))]),
        Dialog::NoWorktree { key, need, path } => {
            let pr = PrRef::parse(key).full();
            let mut v =
                vec![Line::raw(format!("Can't {} for {pr}: it has no review worktree on this machine.", need.what()))];
            v.push(Line::from(Span::styled(
                match path {
                    Some(p) => format!(
                        "Its pr.json names {p}, which is gone (gc removes the worktree of a merged or closed PR)."
                    ),
                    None => "No round or preview of it ran here.".to_string(),
                },
                t.muted(),
            )));
            v.push(Line::raw(""));
            v.push(Line::raw("p previews a round, which makes the worktree and posts nothing; r runs a round."));
            v.push(Line::from(Span::styled(
                "Not run in the PR's state folder instead: it holds no code, and its files (the lock, the records, the \
                 runs) are the CLI's.",
                t.muted(),
            )));
            (" No review worktree ".into(), v)
        }
        Dialog::Mute { key, path, .. } => {
            let r = PrRef::parse(key);
            let v = vec![
                Line::from(vec![Span::raw("Mute "), Span::styled(r.full(), t.bold()), Span::raw("?")]),
                Line::raw(""),
                Line::from(vec![
                    Span::styled(pad("Adds", 9, ""), t.muted()),
                    Span::styled(format!("\"{key}\""), t.accent()),
                ]),
                Line::from(vec![
                    Span::styled(pad("To", 9, ""), t.muted()),
                    Span::raw(format!("the ignore list of {path}")),
                ]),
                Line::raw(""),
                Line::from(Span::styled(
                    "status hides it from then on (--all lists it): it leaves the list at the refresh. :unmute undoes.",
                    t.muted(),
                )),
            ];
            (format!(" Mute {} ", r.short()), v)
        }
        Dialog::LaneUnhold { key, lane, note, .. } => {
            let r = PrRef::parse(key);
            let mut v = vec![
                Line::from(vec![
                    Span::styled(r.full(), t.bold()),
                    Span::raw(" is on hold with its lane "),
                    Span::styled(lane.clone(), t.accent()),
                    Span::raw(match note.as_deref().filter(|n| !n.is_empty()) {
                        Some(n) => format!(": {n}"),
                        None => ".".into(),
                    }),
                ]),
                Line::raw(""),
                Line::from(vec![
                    Span::raw("Take the lane "),
                    Span::styled(lane.clone(), t.bold()),
                    Span::raw(" off hold?"),
                ]),
            ];
            v.push(Line::from(Span::styled(
                "Every PR of the lane leaves ON HOLD at the refresh; one held on its own stays held. The lane can be \
                 put back on hold with gh pr-review lane hold.",
                t.muted(),
            )));
            (format!(" Hold of {} ", r.short()), v)
        }
        Dialog::MuteStale { keys, path, .. } => {
            let mut v = vec![
                Line::from(vec![
                    Span::styled(format!("Mute {}?", crate::mute_stale::prs(keys.len())), t.bold()),
                    Span::raw(" They stay open on GitHub; :unmute brings any back."),
                ]),
                Line::raw(""),
                Line::from(Span::styled(
                    format!(
                        "Their keys go to the ignore list of {path}, in one edit: status, the dashboard and the \
                         shepherd stop showing them. Nothing is posted on GitHub."
                    ),
                    t.muted(),
                )),
                Line::raw(""),
            ];
            v.extend(keys.iter().map(|k| Line::from(Span::styled(format!("\"{k}\""), t.accent()))));
            (" Mute stale PRs ".into(), v)
        }
        Dialog::Session { key, need, path, .. } => {
            let r = PrRef::parse(key);
            let mut v = vec![
                Line::from(vec![Span::raw(format!("{} in ", need.heading())), Span::styled(path.clone(), t.bold())]),
                Line::raw(""),
                Line::from(Span::styled(
                    "The review worktree is the tool's: the next round or preview of this PR resets it (a forced \
                     checkout and a clean), so what you change there does not stay. Commit and push from your own \
                     clone.",
                    t.warn(),
                )),
                Line::from(Span::styled(
                    "While it runs, it holds the PR's locks: a round or preview of this PR is refused until it ends.",
                    t.muted(),
                )),
            ];
            if *need == crate::actions_app::NeedsWorktree::Agent
                && let Ok(Some(tab)) = app.agent_tab()
            {
                v.push(Line::from(Span::styled(
                    format!("It opens in {}: the dashboard stays here.", tab.place()),
                    t.muted(),
                )));
            }
            (format!(" {} ", r.short()), v)
        }
        Dialog::Approve { draft, .. } => super::inbox::approve_lines(app, draft, inner),
    };
    let mut buttons = Vec::new();
    for (i, (label, _)) in dialog.buttons().iter().enumerate() {
        let style = if i == dialog.selected() {
            t.accent().add_modifier(Modifier::BOLD | Modifier::REVERSED)
        } else {
            t.bold()
        };
        buttons.push(Span::styled(format!(" {label} "), style));
        buttons.push(Span::raw("  "));
    }

    // The text's rows at the dialog's width; the popup is as tall as it needs, up to the screen. The buttons and the
    // line above them (blank, or "more") take two rows; the borders two.
    let para_lines = lines.clone();
    let para = Paragraph::new(lines).wrap(Wrap { trim: false });
    let rows = para.line_count(w.saturating_sub(4));
    let room = area.height.saturating_sub(2 + 2 + 2) as usize;
    let text_h = rows.min(room);
    let rect = popup(area, w, text_h as u16 + 4);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(title, t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    let body = block.inner(rect);
    let view = &mut app.dialog_view;
    view.rows = rows;
    view.height = text_h;
    view.scroll = view.scroll.min(view.max_scroll());
    let scroll = view.scroll;
    let more = scroll + text_h < rows;
    // The rows drawn now: the text's, less the two the hint and the buttons take when the screen is too short.
    let shown = text_h.min(body.height.saturating_sub(2) as usize);
    view.drew(layout_digest(&para_lines, area), scroll, scroll + shown);

    frame.render_widget(Clear, rect);
    frame.render_widget(block, rect);
    let text_area = Rect { height: (text_h as u16).min(body.height), ..body };
    frame.render_widget(para.scroll((scroll as u16, 0)), text_area);
    if body.height >= 2 && more {
        let hint = format!("{} more below: j or {} scrolls", t.sym("↓", "v"), t.sym("↓", "down"));
        let hint = Line::from(Span::styled(truncate(&hint, body.width as usize, t.ellipsis()), t.warn()));
        frame.render_widget(Paragraph::new(hint), Rect { y: body.bottom() - 2, height: 1, ..body });
    }
    if body.height >= 1 {
        frame.render_widget(Paragraph::new(Line::from(buttons)), Rect { y: body.bottom() - 1, height: 1, ..body });
    }
}

/// A digest of a dialog's text and the screen's size: the rows drawn count for this text at this size only.
fn layout_digest(lines: &[Line], area: Rect) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    (area.width, area.height).hash(&mut h);
    for line in lines {
        for span in &line.spans {
            span.content.hash(&mut h);
        }
        '\n'.hash(&mut h);
    }
    h.finish()
}

/// The `r`/`p` dialog once the loop check answered: the PR, the account, what the check says, the command.
fn launch_lines(app: &App, l: &Launch, inner: usize) -> (String, Vec<Line<'static>>) {
    let t = &app.theme;
    let short = PrRef::parse(&l.key).short();
    let pr = app.status.as_ref().and_then(|s| s.find(&l.key));
    let kv = |k: &str, v: Vec<Span<'static>>| {
        let mut spans = vec![Span::styled(pad(k, 9, ""), t.muted())];
        spans.extend(v);
        Line::from(spans)
    };
    let mut lines = Vec::new();
    let title_text = pr.map(|p| p.title.clone()).unwrap_or_default();
    lines.push(kv(
        "PR",
        vec![
            Span::styled(PrRef::parse(&l.key).full(), t.bold()),
            Span::raw(format!("  {}", truncate(&title_text, inner.saturating_sub(12 + l.key.len()), t.ellipsis()))),
        ],
    ));
    let next = l.check.as_ref().ok().and_then(|a| a.decision.next_round);
    let title = match (l.kind.name(), next) {
        ("round", Some(n)) => format!(" Run round {n} on {short} "),
        ("round", None) => format!(" Run a round on {short} "),
        (_, Some(n)) => format!(" Preview round {n} of {short} "),
        _ => format!(" Preview a round of {short} "),
    };
    match &l.check {
        Err(e) => {
            lines.push(kv("Check", vec![Span::styled(format!("{} {e}", t.cross()), t.bad())]));
            return (title, lines);
        }
        Ok(a) => {
            // Who the job runs as, on the PR's host: the account that posts the round.
            let who = vec![Span::styled(a.login.clone(), t.bold()), Span::raw(format!(" on {}", a.host))];
            lines.push(kv("As", who));
            // The model the job runs with: the command has --model only for the dashboard's.
            let mut model = vec![Span::raw(app.model_text())];
            if let Some(k) = app.dialog_model_key().map(|k| k.display(t.ascii)) {
                model.push(Span::styled(format!("  {k} changes it"), t.muted()));
            }
            lines.push(kv("Model", model));
            let d = &a.decision;
            let label = d.label.map(|l| l.name().to_string()).unwrap_or_else(|| "no rounds yet".into());
            let series: Vec<String> = d.series.iter().map(|b| b.map_or("-".into(), |n| n.to_string())).collect();
            let mut loop_spans = vec![Span::styled(label, d.label.map_or(t.muted(), |l| t.label(l)))];
            if !series.is_empty() {
                loop_spans.push(Span::styled(format!(" {} blocking {}", t.dot(), series.join(" ")), t.muted()));
            }
            lines.push(kv("Loop", loop_spans));
            if let Some(m) = l.not_mergeable() {
                let status = m.status.as_deref().unwrap_or("?").to_lowercase();
                lines.push(kv(
                    "Merge",
                    vec![Span::styled(format!("GitHub can't merge it as it is ({status})"), t.bad())],
                ));
            }
            let (verdict, style) = match (a.code, d.decision.as_deref()) {
                (8, _) => (
                    format!("not mergeable: {}", l.not_mergeable().map(|m| m.why()).unwrap_or_default()),
                    t.bad().add_modifier(Modifier::BOLD),
                ),
                (3, _) => ("stop: the loop check stops this round".to_string(), t.bad().add_modifier(Modifier::BOLD)),
                (5, _) => {
                    let since = next.map_or("the last round".to_string(), |n| format!("round {}", n.saturating_sub(1)));
                    (format!("nothing new: no new commits since {since}"), t.warn())
                }
                (_, Some("warn")) => ("warn: the round runs, with a warning".to_string(), t.warn()),
                _ => ("run".to_string(), t.good()),
            };
            lines.push(kv("Check", vec![Span::styled(verdict, style)]));
            if let Some(r) = d.reason.as_deref().filter(|r| !r.is_empty()) {
                lines.push(kv("Why", vec![Span::raw(r.to_string())]));
            }
            if let Some(s) = d.suggestion.as_deref().filter(|s| !s.is_empty()) {
                lines.push(kv("Next", vec![Span::raw(s.to_string())]));
            }
            if a.code == 3 {
                let ask = "a asks an agent instead, in the review worktree, with a brief of the PR's history";
                lines.push(kv("", vec![Span::styled(ask, t.muted())]));
            }
        }
    }
    if let Some(m) = l.not_mergeable() {
        merge_lines(app, l, m, &mut lines);
        return (title, lines);
    }
    let what = match (l.kind.name(), l.forced()) {
        ("round", false) => "It runs in the background and posts its review on the PR.",
        ("round", true) => "Run anyway: --force-round runs it past the check, and posts its review on the PR.",
        (_, false) => "It runs in the background and posts nothing (--no-post).",
        (_, true) => "Run anyway: --force-round runs it past the check; it posts nothing (--no-post).",
    };
    lines.push(Line::raw(""));
    lines.push(Line::from(Span::styled(what, t.muted())));
    if l.kind == JobKind::Round {
        lines.extend(round_writes(t));
    } else if app.jobs_enabled() {
        lines
            .push(Line::from(Span::styled("When it finishes, open Jobs to read or post the saved review.", t.muted())));
    }
    let cmd = shell_line(&app.launch_argv(l));
    lines.push(Line::from(vec![Span::styled("$ ", t.muted()), Span::styled(cmd, t.accent())]));
    (title, lines)
}

/// What a round writes on GitHub besides its review, for every dialog that starts one: its confirmation names each.
fn round_writes(t: &Theme) -> [Line<'static>; 2] {
    [
        // The review does not exist before the round writes it: a preview shows it first.
        Line::from(Span::styled("Posts the review it writes; p previews it without posting.", t.muted())),
        // Posting also writes the PR's follow-up issue (lib/followups.sh): the confirmation says so.
        Line::from(Span::styled("Later items go to the PR's follow-up issue (config: follow_up_issues).", t.muted())),
    ]
}

/// The end of the dialog for a PR GitHub can't merge as it is: the notice for its author, exactly as it would be
/// posted, and what each button runs. No review runs unless asked for.
fn merge_lines(app: &App, l: &Launch, m: &MergeCheck, lines: &mut Vec<Line<'static>>) {
    let t = &app.theme;
    let muted = |s: String| Line::from(Span::styled(s, t.muted()));
    let cmd = |argv: Vec<String>| {
        Line::from(vec![Span::styled("$ ", t.muted()), Span::styled(shell_line(&argv), t.accent())])
    };
    lines.push(Line::raw(""));
    let author = m.author.as_deref().map_or("its author".to_string(), |a| format!("@{a}"));
    match (l.kind, m.notice.as_deref(), m.told.as_deref()) {
        (JobKind::Preview, _, _) => lines.push(muted("No review runs, and a preview posts nothing.".into())),
        (_, None, _) if m.verdict == "closed" => lines.push(muted("No review runs, and nothing is posted.".into())),
        (_, None, _) => lines.push(muted("This is your own PR: no review runs, and no notice is posted.".into())),
        (_, Some(_), Some("yes")) => lines.push(muted(format!(
            "{author} was already told, for this commit: no review runs, and no new notice is posted."
        ))),
        (_, Some(notice), told) => {
            lines.push(Line::from(Span::styled(
                format!("Post notice: no review runs; this comment goes to {author} on the PR:"),
                t.bold(),
            )));
            for line in notice.lines() {
                lines.push(Line::from(vec![Span::styled("│ ", t.muted()), Span::raw(line.to_string())]));
            }
            if told == Some("unknown") {
                lines.push(muted(
                    "The PR's comments could not be read: before posting, the job reads them again, and posts nothing \
                     if the notice is already there or they still can't be read."
                        .into(),
                ));
            }
            lines.push(muted("It posts this text only: the job posts nothing if the notice changed since.".into()));
            if let Some(argv) = app.notice_argv(l) {
                lines.push(cmd(argv));
            }
            lines.push(Line::raw(""));
        }
    }
    let anyway = match l.kind {
        JobKind::Preview => {
            "Preview anyway: --skip-merge-check runs it past the merge check; it posts nothing (--no-post)."
        }
        _ => "Review anyway: --skip-merge-check runs it past the merge check, and posts its review on the PR.",
    };
    lines.push(muted(anyway.into()));
    if l.force_round() {
        lines.push(muted("The loop check stops it too: --force-round runs it past that check.".into()));
    }
    if l.kind == JobKind::Round {
        lines.extend(round_writes(t));
    }
    lines.push(cmd(app.launch_argv(l)));
}

/// The toasts, newest at the bottom, in a box above the footer on the right of `area` (whose bottom row is the
/// line above the footer).
pub fn render_toasts(frame: &mut Frame, app: &App, area: Rect) -> Option<Rect> {
    let t = &app.theme;
    if app.toasts.is_empty() || area.height < 4 || area.width < 20 {
        return None;
    }
    let max = (area.width as usize).saturating_sub(6).min(90);
    let lines: Vec<Line> = app
        .toasts
        .iter()
        .map(|m| {
            let (sym, style) = match m.toast.level {
                Level::Good => (t.sym("✓", "+"), t.good()),
                Level::Warn => (t.sym("■", "#"), t.warn()),
                Level::Bad => (t.cross(), t.bad()),
            };
            Line::from(vec![
                Span::styled(format!("{sym} "), style.add_modifier(Modifier::BOLD)),
                Span::raw(truncate(&m.toast.text, max.saturating_sub(2), t.ellipsis())),
            ])
        })
        .collect();
    let w = lines.iter().map(|l| l.width()).max().unwrap_or(0) as u16 + 4;
    let h = (lines.len() as u16 + 2).min(area.height);
    let rect = Rect::new(area.right().saturating_sub(w + 1), area.bottom().saturating_sub(h), w, h);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(Lines::for_theme(t).border_set())
        .border_style(t.muted())
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, rect);
    frame.render_widget(Paragraph::new(lines).block(block), rect);
    Some(rect)
}

/// The header's job counts: `⟳ 2 jobs running · 1 queued`, nothing without jobs.
pub fn counts_text(app: &App) -> Option<String> {
    let (running, queued) = (app.jobs.running(), app.jobs.queued());
    if running + queued == 0 {
        return None;
    }
    let mut s = format!("{} {running} job{} running", app.theme.spinner(), if running == 1 { "" } else { "s" });
    if queued > 0 {
        s.push_str(&format!(" {} {queued} queued", app.theme.dot()));
    }
    Some(s)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn durations() {
        assert_eq!(duration(5), "5s");
        assert_eq!(duration(245), "4m 05s");
        assert_eq!(duration(3600 + 7 * 60 + 9), "1h 07m");
    }
}
