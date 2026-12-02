//! The shepherd's inbox (`I`): every pending draft, newest first, and the selected one's text, exactly as it would be
//! posted. The Shepherd tab of the detail draws a PR's drafts with the same pane (`draft_text`).
//!
//! `▌ widgets#813  comment.loop-check  32m  mira-dev  Churning for 14 rounds…`

use super::detail::kv;
use super::markdown;
use super::{pad, truncate, width};
use crate::app::App;
use crate::model::{Proposal, age, parse_time};
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Wrap};

/// What approving the draft does, in a few words: "a comment on the PR, then re-requests a review from ann".
pub fn posts_text(p: &Proposal) -> String {
    let r = p.pr_ref();
    match p.action.as_str() {
        "comment.loop-check" => "a comment on the PR".into(),
        "comment.nudge" if p.reviewers.is_empty() => "a comment on the PR".into(),
        "comment.nudge" => format!("a comment on the PR, then re-requests a review from {}", p.reviewers.join(", ")),
        "issue.follow-ups" => {
            format!("an issue in {}/{}, then a comment on #{} that links it", r.owner, r.repo, r.number)
        }
        "none" => "nothing: the reason only".into(),
        other => format!("what {other} does (an action this dashboard does not know)"),
    }
}

/// The draft's age at `now`: `32m`; `?` without a time.
pub fn draft_age(p: &Proposal, now: i64) -> String {
    p.created_at.as_deref().and_then(parse_time).map_or("?".into(), |at| age(now - at))
}

/// A draft, as the inbox's right side and the Shepherd tab show it: the PR (`with_pr`), the action and its risk, who
/// posts it, why, what it posts, then the text it posts, rendered as Markdown (an issue's title, then its body, and the
/// comment that links it).
pub fn draft_text(app: &App, p: &Proposal, width: usize, with_pr: bool) -> Text<'static> {
    let t = &app.theme;
    let dot = format!(" {} ", t.dot());
    let mut lines = Vec::new();
    let r = p.pr_ref();
    if with_pr {
        let reference = r.full();
        lines.push(Line::from(vec![
            Span::styled(reference.clone(), t.bold()),
            Span::raw("  "),
            Span::raw(truncate(&p.title, width.saturating_sub(super::width(&reference) + 2), t.ellipsis())),
        ]));
    }
    let risk = p.risk();
    let risk_style = if risk == crate::model::Risk::High { t.bad() } else { t.muted() };
    lines.push(Line::from(vec![
        Span::styled(p.action.clone(), t.accent().add_modifier(Modifier::BOLD)),
        Span::styled(dot.clone(), t.muted()),
        Span::styled(risk.name(), risk_style),
        Span::styled(format!("{dot}{} ago{dot}{}", draft_age(p, app.now), p.id), t.muted()),
    ]));
    lines.push(Line::raw(""));
    lines.extend(kv(t, "As", vec![Span::raw(p.account_text())], width));
    let why = if p.reason.trim().is_empty() {
        t.sym("—", "-").to_string()
    } else {
        p.reason.split_whitespace().collect::<Vec<_>>().join(" ")
    };
    lines.extend(kv(t, "Why", vec![Span::raw(why)], width));
    lines.extend(kv(t, "Posts", vec![Span::raw(posts_text(p))], width));
    if p.action == "none" {
        return Text::from(lines);
    }
    lines.push(Line::raw(""));
    let rule =
        format!("{} the text it posts {}", t.sym("──", "--"), t.sym("─", "-").repeat(width.saturating_sub(22).min(40)));
    lines.push(Line::from(Span::styled(rule, t.muted())));
    let issue = p.action == "issue.follow-ups";
    if issue {
        let title = p.issue_title.clone().unwrap_or_default();
        lines.extend(kv(t, "Issue", vec![Span::styled(title, t.bold())], width));
        lines.push(Line::raw(""));
    }
    match &p.text {
        Some(Ok(text)) => lines.extend(markdown::render(text, t).lines),
        Some(Err(e)) => {
            lines.push(Line::from(Span::styled(format!("{} could not read the text: {e}", t.cross()), t.bad())))
        }
        None => lines.push(Line::from(Span::styled("No text: this draft names no file.", t.bad()))),
    }
    if issue {
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled(
            format!(
                "Then on #{}, a comment that links it: \"The findings that can wait are follow-ups: <the issue's URL>\"",
                r.number
            ),
            t.muted(),
        )));
    }
    Text::from(lines)
}

/// The drafts: a heading, then one row each.
pub fn render_list(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let t = &t;
    let mut out = Vec::new();
    let pending = app.inbox.pending();
    let n = pending.len();
    let mut head = vec![
        Span::raw("  "),
        Span::styled("SHEPHERD DRAFTS", t.accent().add_modifier(Modifier::BOLD)),
        Span::styled(format!(" {n}"), t.muted()),
    ];
    if app.inbox.reading.is_some() {
        head.push(Span::styled(format!("  {} reading", t.spinner()), t.muted()));
    }
    out.push(Line::from(head));
    // The error and the empty inbox's words wrap; the rows don't.
    let mut notices = Vec::new();
    if let Some(e) = &app.inbox.error {
        let what = if app.inbox.data.is_some() {
            "could not read the inbox again, showing the last one"
        } else {
            "could not read the inbox"
        };
        notices.push(Line::from(Span::styled(format!("{} {what}: {e}", t.cross()), t.bad())));
    }
    if app.inbox.data.is_none() && app.inbox.error.is_none() {
        notices.push(Line::from(Span::styled(format!("Loading{}", t.ellipsis()), t.muted())));
    } else if n == 0 && app.inbox.data.is_some() {
        notices.push(Line::raw(""));
        notices.push(Line::from(Span::styled("No drafts wait for you.", t.muted())));
        let s = app.keymap.hint(crate::keys::Action::Shepherd, t.ascii);
        let run = match s {
            Some(k) => format!(
                "{k} runs the shepherd on the PR selected in the dashboard; gh pr-review shepherd, on every PR that \
                 needs a move."
            ),
            None => "gh pr-review shepherd drafts the next move of every PR that needs one.".into(),
        };
        notices.push(Line::from(Span::styled(run, t.muted())));
    }
    let notices = Paragraph::new(notices).wrap(Wrap { trim: false });
    let notice_rows = (notices.line_count(area.width.saturating_sub(2)) as u16).min(area.height.saturating_sub(1));
    let head_rows = 1 + notice_rows as usize;
    let room = (area.height as usize).saturating_sub(head_rows).max(1);
    let selected = app.inbox.selected_row();
    // The selected row in view.
    let mut offset = app.inbox.list_offset;
    if let Some(sel) = selected {
        if sel < offset {
            offset = sel;
        } else if sel >= offset + room {
            offset = sel + 1 - room;
        }
    }
    offset = offset.min(n.saturating_sub(room));
    let ref_w = pending.iter().map(|p| width(&p.pr_ref().short())).max().unwrap_or(8).min(18);
    let action_w = pending.iter().map(|p| width(&p.action)).max().unwrap_or(8).min(20);
    let acct_w = pending.iter().map(|p| p.account.as_ref().map_or(1, |a| width(&a.user))).max().unwrap_or(4).min(14);
    let focused = !app.inbox.text_focus;
    let total = (area.width as usize).saturating_sub(1);
    for (i, p) in pending.iter().enumerate().skip(offset).take(room) {
        let is_sel = selected == Some(i);
        let bar_style = if focused { t.accent() } else { t.muted() };
        let mut spans = vec![
            if is_sel { Span::styled(t.bar(), bar_style) } else { Span::raw(" ") },
            Span::raw(" "),
            Span::styled(pad(&p.pr_ref().short(), ref_w, t.ellipsis()), if is_sel { t.bold() } else { Style::new() }),
            Span::raw("  "),
            Span::styled(pad(&p.action, action_w, t.ellipsis()), t.accent()),
            Span::raw("  "),
            Span::styled(format!("{:>3}", draft_age(p, app.now)), t.muted()),
            Span::raw("  "),
            Span::styled(pad(p.account.as_ref().map_or("?", |a| a.user.as_str()), acct_w, t.ellipsis()), t.muted()),
            Span::raw("  "),
        ];
        let used: usize = spans.iter().map(Span::width).sum();
        let reason = p.reason.split_whitespace().collect::<Vec<_>>().join(" ");
        spans.push(Span::styled(
            truncate(&reason, total.saturating_sub(used), t.ellipsis()),
            if is_sel { t.bold() } else { Style::new() },
        ));
        out.push(Line::from(spans));
    }
    drop(pending);
    app.inbox.list_offset = offset;
    app.inbox.list_height = room;
    let rows = out.split_off(1);
    frame.render_widget(Paragraph::new(out), Rect { height: 1.min(area.height), ..area });
    let notice_area = Rect { x: area.x + 1, y: area.y + 1, width: area.width.saturating_sub(2), height: notice_rows };
    frame.render_widget(notices, notice_area);
    let rows_area = Rect { y: area.y + 1 + notice_rows, height: area.height.saturating_sub(1 + notice_rows), ..area };
    frame.render_widget(Paragraph::new(rows), rows_area);
}

/// The selected draft's text, scrolled where the reader left it: beside the list (140 columns or more), below it (100
/// to 139), or full screen on `enter` (narrower).
pub fn render_text(frame: &mut Frame, app: &mut App, area: Rect) {
    if area.height == 0 || area.width < 10 {
        return;
    }
    // One column of margin before the border.
    let area = Rect { width: area.width - 1, ..area };
    let Some(p) = app.inbox.selected_draft().cloned() else {
        app.inbox.content_height = 0;
        return;
    };
    let text = draft_text(app, &p, area.width as usize, true);
    let para = Paragraph::new(text).wrap(Wrap { trim: false });
    let rows = para.line_count(area.width) as u16;
    app.inbox.content_height = rows;
    app.inbox.view_height = area.height;
    app.inbox.scroll = app.inbox.scroll.min(rows.saturating_sub(area.height));
    frame.render_widget(para.scroll((app.inbox.scroll, 0)), area);
}

/// `A`'s confirm: where it posts (the PR, or the repo for an issue), as whom, the action and its risk, why, then the
/// exact text, as it is posted (not rendered: the marker and the footer show), and the command that posts it.
pub fn approve_lines(app: &App, p: &Proposal, width: usize) -> (String, Vec<Line<'static>>) {
    let t = &app.theme;
    let r = p.pr_ref();
    // A key and its value, wrapped under the value.
    let kv = |k: &str, v: Vec<Span<'static>>| kv(t, k, v, width);
    let mut lines = Vec::new();
    lines.extend(kv("PR", vec![Span::styled(r.full(), t.bold()), Span::raw(format!("  {}", p.title))]));
    if p.action == "issue.follow-ups" {
        lines.extend(kv(
            "Target",
            vec![Span::raw(format!("a new issue in {}/{}, then a comment on the PR", r.owner, r.repo))],
        ));
    }
    let who = match &p.account {
        Some(a) if !a.user.is_empty() => {
            vec![Span::styled(a.user.clone(), t.bold()), Span::raw(format!(" on {}", a.host))]
        }
        _ => vec![Span::raw(p.account_text())],
    };
    lines.extend(kv("As", who));
    let risk = p.risk();
    let risk_style = if risk == crate::model::Risk::High { t.bad().add_modifier(Modifier::BOLD) } else { t.muted() };
    lines.extend(kv(
        "Action",
        vec![
            Span::styled(p.action.clone(), t.accent()),
            Span::styled(format!(" {} ", t.dot()), t.muted()),
            Span::styled(risk.name(), risk_style),
        ],
    ));
    let why = p.reason.split_whitespace().collect::<Vec<_>>().join(" ");
    lines.extend(kv("Why", vec![Span::raw(why)]));
    lines.extend(kv("Posts", vec![Span::raw(posts_text(p))]));
    let title = format!(" Approve the shepherd's draft for {} ", r.short());
    if p.action == "none" {
        lines.push(Line::raw(""));
        lines.push(Line::from(Span::styled("Nothing is posted: approving records it as applied.", t.muted())));
        return (title, lines);
    }
    lines.push(Line::raw(""));
    let rule = |label: &str| {
        Line::from(Span::styled(format!("{} {label} {}", t.sym("──", "--"), t.sym("─", "-").repeat(24)), t.muted()))
    };
    if p.action == "issue.follow-ups" {
        lines.extend(kv("Issue", vec![Span::styled(p.issue_title.clone().unwrap_or_default(), t.bold())]));
        lines.push(rule("the issue's body, exactly"));
    } else {
        lines.push(rule("the exact text"));
    }
    match &p.text {
        Some(Ok(text)) => lines.extend(text.replace("\r\n", "\n").lines().map(|l| Line::raw(l.to_string()))),
        Some(Err(e)) => {
            lines.push(Line::from(Span::styled(format!("{} could not read the text: {e}", t.cross()), t.bad())));
            lines.push(Line::from(Span::styled(
                "It can't be approved here: gh pr-review shepherd approve shows it.",
                t.muted(),
            )));
            return (title, lines);
        }
        None => {
            lines.push(Line::from(Span::styled("No text: this draft names no file.", t.bad())));
            return (title, lines);
        }
    }
    lines.push(Line::from(Span::styled(t.sym("─", "-").repeat(40), t.muted())));
    if p.action == "issue.follow-ups" {
        lines.push(Line::from(Span::styled(
            format!("Then on #{}: \"The findings that can wait are follow-ups: <the issue's URL>\"", r.number),
            t.muted(),
        )));
    }
    lines.push(Line::from(Span::styled(
        "Under the PR's lock, the CLI reads the PR again: if it changed since the draft, the draft is stale and \
         nothing is posted.",
        t.muted(),
    )));
    let mut argv = app.cli.clone().unwrap_or_else(|| vec!["gh".into(), "pr-review".into()]);
    argv.extend(["shepherd".into(), "approve".into(), p.id.clone(), "-y".into()]);
    lines.push(Line::from(vec![
        Span::styled("$ ", t.muted()),
        Span::styled(crate::jobs_app::shell_line(&argv), t.accent()),
    ]));
    (title, lines)
}

/// `X`: the one-line reason, what rejecting does, and the draft it rejects.
pub fn render_reject(frame: &mut Frame, app: &mut App, area: Rect) {
    let t = app.theme.clone();
    let Some((p, input)) = &app.inbox.reject else { return };
    let w = area.width.saturating_sub(4).min(80);
    let inner = w.saturating_sub(4) as usize;
    let r = p.pr_ref();
    // The end of the input shows when it is longer than the line.
    let room = inner.saturating_sub(3);
    let chars: Vec<char> = input.chars().collect();
    let mut start = 0;
    while start < chars.len() && width(&chars[start..].iter().collect::<String>()) + width(t.ellipsis()) > room {
        start += 1;
    }
    let shown = if start == 0 {
        input.clone()
    } else {
        format!("{}{}", t.ellipsis(), chars[start..].iter().collect::<String>())
    };
    let mut lines = vec![
        Line::from(vec![
            Span::styled("> ", t.accent().add_modifier(Modifier::BOLD)),
            Span::styled(shown, t.bold()),
            Span::styled(t.sym("▏", "_"), t.accent()),
        ]),
        Line::from(Span::styled(
            pad(
                if input.trim().is_empty() {
                    "Optional: a reason, kept with the rejected draft"
                } else {
                    "enter rejects it, with this reason"
                },
                inner,
                t.ellipsis(),
            ),
            t.muted(),
        )),
        Line::raw(""),
    ];
    let mut text = Vec::new();
    text.extend(kv(
        &t,
        "Draft",
        vec![Span::styled(p.action.clone(), t.accent()), Span::raw(format!(" on {}", r.full()))],
        inner,
    ));
    let why = p.reason.split_whitespace().collect::<Vec<_>>().join(" ");
    text.extend(kv(&t, "Why", vec![Span::raw(why)], inner));
    text.push(Line::raw(""));
    text.push(Line::from(Span::styled(
        format!("The shepherd won't propose {} on #{} again until the PR changes.", p.action, r.number),
        t.muted(),
    )));
    lines.extend(text);
    let para = Paragraph::new(lines).wrap(Wrap { trim: false });
    let h = (para.line_count(inner as u16) as u16 + 2).min(area.height.saturating_sub(2));
    let popup = Rect::new(area.x + (area.width - w) / 2, area.y + 3.min(area.height.saturating_sub(h)), w, h);
    let block = Block::new()
        .borders(Borders::ALL)
        .border_set(super::Lines::for_theme(&t).border_set())
        .border_style(t.accent())
        .title(Line::from(Span::styled(format!(" Reject {} ", p.id), t.accent().add_modifier(Modifier::BOLD))))
        .padding(ratatui::widgets::Padding::horizontal(1));
    frame.render_widget(Clear, popup);
    frame.render_widget(para.block(block), popup);
}
