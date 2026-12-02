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
use ratatui::widgets::{Paragraph, Wrap};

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
        "—".to_string()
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
    if let Some(e) = &app.inbox.error {
        let what = if app.inbox.data.is_some() {
            "could not read the inbox again, showing the last one"
        } else {
            "could not read the inbox"
        };
        out.push(Line::from(Span::styled(format!(" {} {what}: {e}", t.cross()), t.bad())));
    }
    if app.inbox.data.is_none() && app.inbox.error.is_none() {
        out.push(Line::from(Span::styled(format!(" Loading{}", t.ellipsis()), t.muted())));
    } else if n == 0 && app.inbox.data.is_some() {
        out.push(Line::raw(""));
        out.push(Line::from(Span::styled(" No drafts wait for you.", t.muted())));
        let s = app.keymap.hint(crate::keys::Action::Shepherd, t.ascii);
        let run = match s {
            Some(k) => format!(
                " {k} runs the shepherd on the PR selected in the dashboard; gh pr-review shepherd, on every PR that \
                 needs a move."
            ),
            None => " gh pr-review shepherd drafts the next move of every PR that needs one.".into(),
        };
        out.push(Line::from(Span::styled(run, t.muted())));
    }
    let head_rows = out.len();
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
    frame.render_widget(Paragraph::new(out), area);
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
