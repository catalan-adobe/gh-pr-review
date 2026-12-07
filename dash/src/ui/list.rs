//! The PR list: a header per group (a repository or a lane, NO LANE, ON HOLD), then a row per PR, for what to do next:
//! its stage, its number and its next action, then its title.
//!
//! `▌•⟳ NOW  #823 Run round 3 · 9d   → #823 Title`: before the stage, what marks the row (unread, a job, shepherd
//! drafts; the first two). With `i`, the label, creator, rounds, sparkline and flags before the title:
//! `▌ ✎ NOW  #813 Run round 15   ● Churning  @mira-dev 14 …▅▆▅▅▅▆▆▄▅▅ ⚑stuck,big → #823 Title`. On ON
//! HOLD's rows, the repository before the number, and the hold's note for the next action. In the lane view, every row
//! has the repository (a lane crosses repositories); a held lane is a sub-header in ON HOLD, its rows indented under it.

use super::sparkline::{Trend, sparkline, trend};
use super::{pad, truncate, width};
use crate::app::{App, ListRow};
use crate::grouping::{GroupId, Grouping, Head};
use crate::keys::Focus;
use crate::model::{Hold, Label, Pr, PrRef, Stage, Status, age, parse_time};
use crate::mouse_app::ListLine;
use crate::theme::Theme;
use ratatui::Frame;
use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::Paragraph;

const SPARK_WIDTH: usize = 12;
const LABEL_WIDTH: usize = 10;
const STAGE_WIDTH: usize = 4;
/// The start of the title a row keeps with `i`.
const TITLE_MIN: usize = 7;
/// The start of the repository an ON HOLD row keeps (every row in the lane view), its ellipsis included.
const HELD_REPO_MIN: usize = 7;
/// The start of the note an ON HOLD row keeps (of the next action, a lane view's row).
const NOTE_MIN: usize = 7;
/// The start of the lane's name an ON HOLD row keeps before the lane's note, its ellipsis included.
const LANE_MIN: usize = 5;
/// The start of the next action a row of the lane view keeps with `i`, after its repository: a column more than a
/// note's, as the next action is what the row is for; any more and an 80-column list (the wide layout's at 160) loses
/// the creator.
const LANE_NEXT_MIN: usize = 8;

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

/// A stage older than this shows its age after the verb.
const QUIET: i64 = 7 * 86_400;
/// How far a held lane's sub-header and its rows are indented under ON HOLD.
const SUB_INDENT: usize = 2;
/// How far a group's rows are indented under its header.
const ROW_INDENT: usize = 2;

struct Widths {
    number: usize,
    /// The repository before the number, on the rows that show it (0: none do).
    repo: usize,
    /// The next action's column (on ON HOLD's rows: the repository, then the hold's note).
    next: usize,
    /// With `i`: the label, `@creator`, rounds and sparkline columns.
    info: Option<Info>,
}

struct Info {
    /// 0 when narrow: the symbol only.
    label: usize,
    author: usize,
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
    // One column of margin before the divider.
    let total = (area.width as usize).saturating_sub(1);
    let w = widths(app, total);
    let selected = app.selected_row();
    let focused = app.focus == Focus::List || !app.detail_visible();
    let status = app.status.as_ref().expect("checked above");
    // A drag (the lane view): its row marked, a line under its target's header.
    let drag = app.mouse.drag.as_ref().filter(|_| app.mouse_capture());
    let marker = drag.and_then(|_| app.drag_marker_row());
    let shown = app.list_lines(area.height as usize, marker);
    let mut lines = Vec::with_capacity(shown.len());
    for line in &shown {
        let row_index = match line {
            ListLine::Row(r) => *r,
            ListLine::Gap => {
                lines.push(Line::raw(""));
                continue;
            }
            ListLine::Marker => {
                let pr = drag.map(|d| PrRef::parse(&d.key).short()).unwrap_or_default();
                // Where the target's rows start (a held lane's, under ON HOLD: further in).
                let sub = marker
                    .and_then(|m| app.rows.get(m))
                    .is_some_and(|row| matches!(row, ListRow::Header(head) if matches!(head.id, GroupId::HeldLane(_))));
                let lead = 2 + ROW_INDENT + if sub { SUB_INDENT } else { 0 };
                let text = format!("{}{} move {pr} here", " ".repeat(lead), t.sym("↳", "->"));
                lines.push(Line::from(Span::styled(text, t.accent().add_modifier(Modifier::BOLD))));
                continue;
            }
        };
        let is_sel = selected == Some(row_index);
        let line = match &app.rows[row_index] {
            ListRow::Header(head) => header_line(&t, status, head, is_sel, focused, total),
            ListRow::Pr(i) => match status.prs.get(*i) {
                Some(pr) => {
                    let mut line = pr_line(app, pr, &w, is_sel, focused, total);
                    if drag.is_some_and(|d| d.key == pr.key)
                        && let Some(first) = line.spans.first_mut()
                    {
                        *first = Span::styled(t.sym("≡", "="), t.accent().add_modifier(Modifier::BOLD));
                    }
                    line
                }
                None => Line::raw(""),
            },
        };
        lines.push(line);
    }
    frame.render_widget(Paragraph::new(lines), area);
    app.mouse.list = Some((area, app.list_hits(&shown)));
    app.mouse.forget_target_on_blank();
}

/// The columns, sized over the whole list, not just the viewport, so they don't shift as it scrolls.
fn widths(app: &App, total: usize) -> Widths {
    let status = app.status.as_ref().expect("a list has a status");
    let prs: Vec<&Pr> = app
        .rows
        .iter()
        .filter_map(|row| match row {
            ListRow::Pr(i) => status.prs.get(*i),
            ListRow::Header(..) => None,
        })
        .collect();
    let number = prs.iter().map(|pr| pr.pr_ref().number.len() + 1).max().unwrap_or(0);
    // A long repository name shouldn't crowd out the rest of the row.
    let name_limit = (total / 5).max(1);
    let repo = prs.iter().filter(|pr| shows_repo(app, pr)).map(|pr| width(&pr.pr_ref().repo)).max().unwrap_or(0);
    let repo = repo.min(name_limit);
    // The repository's column and the indent are taken from the next action's, so that the titles line up.
    let next = prs
        .iter()
        .map(|pr| {
            let repo = if shows_repo(app, pr) && repo > 0 { repo + 1 } else { 0 };
            indent(app, pr) + repo + next_cell(app, pr, usize::MAX).iter().map(|(s, _)| width(s)).sum::<usize>()
        })
        .max();
    // ON HOLD's rows keep the start of their repository, of their lane's name (`Docs: `) and of their note; in the lane
    // view, a held lane's rows show their next action (the sub-header has the lane's name and note), and every row
    // keeps a little more of its next action.
    let held_lane = prs
        .iter()
        .filter_map(|pr| match &pr.hold {
            Some(Hold { lane: Some(lane), note: Some(note), .. }) if !note.is_empty() => {
                Some(width(lane).min(LANE_MIN) + 2)
            }
            _ => None,
        })
        .max()
        .unwrap_or(0);
    let after_repo = match app.grouping {
        Grouping::Repository => held_lane + NOTE_MIN,
        Grouping::Lane => LANE_NEXT_MIN,
    };
    let max_rounds = prs.iter().map(|pr| pr.rounds.len()).max().unwrap_or(0);
    // The title keeps the rest, at least three fifths of the row.
    let mut next = next.unwrap_or(0).min((total * 2 / 5).max(12));
    // A held lane's rows (the lane view) are indented inside the next action's column.
    let indented = prs.iter().map(|pr| indent(app, pr)).max().unwrap_or(0);
    let info = app.show_info.then(|| {
        let mut info = Info {
            // Narrow lists keep the symbol and drop the label name.
            label: if total < 72 { 0 } else { LABEL_WIDTH },
            // A long login shouldn't crowd out the rest of the row.
            author: prs.iter().map(|pr| width(&pr.author) + 1).max().unwrap_or(1).min(name_limit),
            rounds: max_rounds.to_string().len().max(2),
            spark: max_rounds.clamp(2, SPARK_WIDTH),
        };
        // The marks before the title and its start keep their room on the row.
        let flags = prs.iter().map(|pr| marks_width(app, pr)).max().unwrap_or(0);
        let before = 2 + ROW_INDENT + STAGE_WIDTH + 1 + number + 1;
        // The rows with the repository before the number (ON HOLD's; every row in the lane view) keep its start, then
        // the start of their note (and of their lane's name before it), or in the lane view of their next action, after
        // a held lane's indent.
        let least = if repo > 0 { indented + repo.min(HELD_REPO_MIN) + 1 + after_repo } else { 0 };
        fit_info(&mut info, &mut next, total.saturating_sub(before + flags + TITLE_MIN), least);
        info
    });
    // The repository gives way to the note or the next action, down to its start.
    let repo = repo.min(HELD_REPO_MIN.max(next.saturating_sub(indented + 1 + after_repo)));
    Widths { number, repo, next, info }
}

/// With `i`, the next action and the columns after it share `room`: the sparkline shrinks first, then the next action,
/// then the label keeps its symbol only, then the next action again, then the sparkline to its least, then the creator,
/// then the next action to its least, then the creator goes. The next action keeps `least` columns, whatever the rest.
fn fit_info(info: &mut Info, next: &mut usize, room: usize, least: usize) {
    let cell = |w: usize| if w > 0 { w + 1 } else { 0 };
    let used = next.saturating_add(1) + 2 + cell(info.label) + cell(info.author) + info.rounds + 1 + info.spark + 1;
    let mut over = used.saturating_sub(room);
    let shrink = |w: &mut usize, min: usize, over: &mut usize| {
        let cut = w.saturating_sub(min).min(*over);
        *w -= cut;
        *over -= cut;
    };
    shrink(&mut info.spark, 6, &mut over);
    shrink(next, least.max(16), &mut over);
    if over > 0 && info.label > 0 {
        over = over.saturating_sub(info.label + 1);
        info.label = 0;
    }
    shrink(next, least.max(12), &mut over);
    shrink(&mut info.spark, 2, &mut over);
    shrink(&mut info.author, 8, &mut over);
    shrink(next, least.max(10), &mut over);
    if over > 0 && info.author > 0 {
        info.author = 0;
    }
}

/// The width of the marks a row shows with `i` before its title: flags, its replacement, draft.
fn marks_width(app: &App, pr: &Pr) -> usize {
    let flags = flags_text(app, pr).map_or(0, |f| width(&f));
    let next = pr.superseded_by.as_ref().map_or(0, |next| width(&link_ref(&pr.pr_ref(), next)) + 3);
    flags + next + if pr.draft { 6 } else { 0 }
}

/// The flags as a row shows them with `i` (`⚑stuck,big `), if any.
fn flags_text(app: &App, pr: &Pr) -> Option<String> {
    let flags: Vec<&str> = pr.flags.iter().map(|f| flag_short(f)).collect();
    (!flags.is_empty()).then(|| format!("{}{} ", app.theme.flag(), flags.join(",")))
}

/// Whether a row shows the repository before the number: in ON HOLD, and in the lane view (a lane crosses
/// repositories).
fn shows_repo(app: &App, pr: &Pr) -> bool {
    pr.is_held() || app.grouping == Grouping::Lane
}

/// A row's indent: under a held lane's sub-header (the lane view), `SUB_INDENT`.
fn indent(app: &App, pr: &Pr) -> usize {
    let held_lane = pr.hold.as_ref().is_some_and(|h| h.lane.is_some());
    if app.grouping == Grouping::Lane && held_lane { SUB_INDENT } else { 0 }
}

/// A group's header: its name (a repository's owner, and its host when it is not github.com; a held lane's note), and
/// on the right its counts per stage (ON HOLD's and a held lane's: how many; an empty lane's: a dash). A folded group's
/// name follows a `▸`; a held lane's header is indented under ON HOLD.
fn header_line(t: &Theme, status: &Status, head: &Head, selected: bool, focused: bool, total: usize) -> Line<'static> {
    let bar_style = if focused { t.accent() } else { t.muted() };
    let mut left = vec![if selected { Span::styled(t.bar(), bar_style) } else { Span::raw(" ") }];
    if matches!(head.id, GroupId::HeldLane(_)) {
        left.push(Span::raw(" ".repeat(SUB_INDENT)));
    }
    left.push(if head.folded { Span::styled(format!("{} ", t.sym("▸", "+")), t.accent()) } else { Span::raw(" ") });
    let name_style = t.accent().add_modifier(Modifier::BOLD);
    let mut right: Vec<Span<'static>> = Vec::new();
    let stages = |right: &mut Vec<Span<'static>>| {
        for stage in Stage::ALL {
            let n = head.counts.stage(stage);
            if n == 0 {
                continue;
            }
            if !right.is_empty() {
                right.push(Span::raw("  "));
            }
            if !t.ascii {
                right.push(Span::styled("●", t.stage(stage)));
            }
            right.push(Span::styled(format!("{n} {}", stage.name()), t.stage(stage)));
        }
        if right.is_empty() {
            right.push(Span::styled(t.sym("—", "-"), t.muted()));
        }
    };
    match &head.id {
        GroupId::Repo { host, owner, repo } => {
            left.push(Span::styled(repo.clone(), name_style));
            left.push(Span::styled(format!("  {owner}"), t.muted()));
            if !host.eq_ignore_ascii_case("github.com") {
                left.push(Span::styled(format!("  ({host})"), t.muted()));
            }
            stages(&mut right);
        }
        GroupId::Lane(name) => {
            left.push(Span::styled(name.clone(), name_style));
            stages(&mut right);
        }
        GroupId::NoLane => {
            left.push(Span::styled("NO LANE", name_style));
            stages(&mut right);
        }
        GroupId::OnHold => {
            left.push(Span::styled("ON HOLD", name_style));
            right.push(Span::styled(head.counts.hold.to_string(), t.muted()));
        }
        GroupId::HeldLane(name) => {
            left.push(Span::styled(name.clone(), t.accent()));
            let lane = status.lanes.as_deref().unwrap_or_default().iter().find(|l| l.name == *name);
            if let Some(note) =
                lane.and_then(|l| l.hold.as_ref()).and_then(|h| h.note.as_deref()).filter(|n| !n.is_empty())
            {
                left.push(Span::raw(format!(": {note}")));
            }
            right.push(Span::styled(head.counts.hold.to_string(), t.muted()));
        }
    }
    let right_w = Line::from(right.clone()).width();
    let room = total.saturating_sub(right_w + 1);
    let mut spans = fit(left, room, t.ellipsis());
    spans.push(Span::raw(" ".repeat(total.saturating_sub(Line::from(spans.clone()).width() + right_w))));
    spans.extend(right);
    Line::from(spans)
}

/// The next action's cell: the verb, and the age of a draft's stage or of one older than a week, dimmed: only when the
/// CLI tells when the stage began (`next.since`; not `null`, nor an older CLI's missing `next`). On ON HOLD's rows, the
/// hold's note instead: a lane's name and its note for a PR held through its lane (in the lane view, its sub-header
/// says them: the verb, dimmed), the verb without a note. `room`: the cell's columns, the lane's name cut to leave the
/// note's start.
fn next_cell(app: &App, pr: &Pr, room: usize) -> Vec<(String, Style)> {
    let t = &app.theme;
    let verb = if pr.verb().is_empty() { t.sym("—", "-").to_string() } else { pr.verb().to_string() };
    match &pr.hold {
        Some(Hold { lane: Some(_), .. }) if app.grouping == Grouping::Lane => vec![(verb, t.muted())],
        Some(Hold { lane: Some(lane), note, .. }) => {
            let Some(note) = note.as_deref().filter(|n| !n.is_empty()) else { return vec![(lane.clone(), t.accent())] };
            // The lane's name gives way to its note, down to its start.
            let note_min = width(note).min(NOTE_MIN);
            let lane = truncate(lane, LANE_MIN.max(room.saturating_sub(2 + note_min)), t.ellipsis());
            vec![(lane, t.accent()), (format!(": {note}"), Style::new())]
        }
        Some(Hold { note: Some(note), .. }) if !note.is_empty() => vec![(note.clone(), Style::new())],
        Some(_) => vec![(verb, t.muted())],
        None => {
            let mut v = vec![(verb, Style::new())];
            let since = pr.since().and_then(parse_time);
            if let Some(secs) = since.map(|s| app.now - s).filter(|secs| pr.draft || *secs > QUIET) {
                v.push((format!(" {} {}", t.dot(), age(secs)), t.muted().add_modifier(Modifier::DIM)));
            }
            v
        }
    }
}

/// Spans cut to `room` columns, ending with `ell` where they are cut.
fn fit(spans: Vec<Span<'static>>, room: usize, ell: &str) -> Vec<Span<'static>> {
    if spans.iter().map(Span::width).sum::<usize>() <= room {
        return spans;
    }
    let mut out = Vec::new();
    let mut left = room;
    for span in spans {
        let w = span.width();
        if w + width(ell) <= left {
            left -= w;
            out.push(span);
            continue;
        }
        let text = if left >= width(ell) {
            format!("{}{ell}", truncate(&span.content, left - width(ell), ""))
        } else {
            String::new()
        };
        out.push(Span::styled(text, span.style));
        break;
    }
    out
}

/// What marks a row, before its stage, one column each, the first two of: unread, a job (running, or waiting in the
/// queue), shepherd drafts (status's count; `I` lists them, `5` shows them, the detail counts them). They end a column
/// before the stage, in the row's indent (`▌ ✎ NOW`); two start right after the bar (`▌⟳✎ NOW`), a held lane's row's
/// after its indent.
fn lead_marks(app: &App, pr: &Pr) -> Vec<Span<'static>> {
    let t = &app.theme;
    let mut marks = Vec::new();
    if app.turn_reads.unread(pr) {
        marks.push(Span::styled(t.sym("•", "*"), t.accent().add_modifier(Modifier::BOLD)));
    }
    if let Some(job) = app.jobs.active_for(&pr.key) {
        let running = job.state == crate::jobs::JobState::Running;
        let style = if running { t.accent() } else { t.muted() };
        marks.push(Span::styled(if running { t.spinner() } else { t.sym("◌", ".") }, style));
    }
    if pr.shepherd_pending > 0 {
        marks.push(Span::styled(t.sym("✎", "%"), t.accent()));
    }
    marks.truncate(ROW_INDENT);
    let used: usize = marks.iter().map(Span::width).sum();
    let mut lead = vec![Span::raw(" ".repeat(ROW_INDENT - used.min(ROW_INDENT)))];
    lead.extend(marks);
    lead.push(Span::raw(" "));
    lead
}

fn pr_line(app: &App, pr: &Pr, w: &Widths, selected: bool, focused: bool, total: usize) -> Line<'static> {
    let t = &app.theme;
    let dim = pr.is_superseded() || pr.label == Label::Stale;
    let mut spans: Vec<Span<'static>> = Vec::new();

    let bar_style = if focused { t.accent() } else { t.muted() };
    spans.push(if selected { Span::styled(t.bar(), bar_style) } else { Span::raw(" ") });
    // A held lane's rows: their marks are indented with them, a column before their stage.
    spans.push(Span::raw(" ".repeat(indent(app, pr))));
    spans.extend(lead_marks(app, pr));
    let stage = pr.stage();
    spans.push(Span::styled(pad(stage.name(), STAGE_WIDTH, ""), t.stage(stage)));
    spans.push(Span::raw(" "));
    let r = pr.pr_ref();
    let reference_style = if selected { t.bold() } else { Style::new() };
    let mut next_w = w.next.saturating_sub(indent(app, pr));
    if shows_repo(app, pr) && w.repo > 0 {
        spans.push(Span::styled(pad(&r.repo, w.repo, t.ellipsis()), reference_style));
        spans.push(Span::raw(" "));
        next_w = next_w.saturating_sub(w.repo + 1);
    }
    let number = format!("#{}", r.number);
    spans.push(Span::styled(format!("{number:>width$}", width = w.number), reference_style));
    spans.push(Span::raw(" "));
    let next: Vec<Span<'static>> =
        next_cell(app, pr, next_w).into_iter().map(|(s, style)| Span::styled(s, style)).collect();
    let next = fit(next, next_w, t.ellipsis());
    let used: usize = next.iter().map(Span::width).sum();
    spans.extend(next);
    spans.push(Span::raw(" ".repeat(next_w.saturating_sub(used) + 1)));
    if let Some(info) = &w.info {
        let label_style = t.label(pr.label);
        spans.push(Span::styled(t.label_symbol(pr.label), label_style));
        spans.push(Span::raw(" "));
        if info.label > 0 {
            spans.push(Span::styled(pad(pr.label.name(), info.label, t.ellipsis()), label_style));
            spans.push(Span::raw(" "));
        }
        if info.author > 0 {
            let creator = if pr.author.is_empty() { t.sym("—", "-").into() } else { format!("@{}", pr.author) };
            spans.push(Span::styled(pad(&creator, info.author, t.ellipsis()), t.muted()));
            spans.push(Span::raw(" "));
        }
        let rounds = if pr.rounds.is_empty() { String::new() } else { pr.rounds.len().to_string() };
        spans.push(Span::styled(format!("{rounds:>width$}", width = info.rounds), t.muted()));
        spans.push(Span::raw(" "));
        let series = pr.blocking_series();
        let spark_style = match trend(&series) {
            Trend::Down => t.good(),
            Trend::NotDown => t.bad(),
            Trend::Unknown => t.muted(),
        };
        spans.push(Span::styled(pad(&sparkline(&series, info.spark, t.ascii), info.spark, ""), spark_style));
        spans.push(Span::raw(" "));
    }

    let used: usize = spans.iter().map(Span::width).sum();
    let mut room = total.saturating_sub(used);
    let push = |spans: &mut Vec<Span<'static>>, text: String, style: Style, room: &mut usize| {
        let text = truncate(&text, *room, t.ellipsis());
        *room = room.saturating_sub(width(&text));
        spans.push(Span::styled(text, style));
    };
    if let Some(flags) = w.info.as_ref().and_then(|_| flags_text(app, pr)) {
        push(&mut spans, flags, t.warn(), &mut room);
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

    /// With `i` and little room, the sparkline and the next action give way first, the creator last.
    #[test]
    fn info_columns_shrink_in_turn() {
        let wide = || Info { label: LABEL_WIDTH, author: 10, rounds: 2, spark: SPARK_WIDTH };
        let used = |info: &Info, next: usize| {
            let cell = |w: usize| if w > 0 { w + 1 } else { 0 };
            next + 1 + 2 + cell(info.label) + cell(info.author) + info.rounds + 1 + info.spark + 1
        };
        let (mut info, mut next) = (wide(), 30);
        fit_info(&mut info, &mut next, 200, 0);
        assert_eq!((next, info.spark, info.label, info.author), (30, SPARK_WIDTH, LABEL_WIDTH, 10), "room enough");
        for room in [60, 40, 35, 30, 20] {
            let (mut info, mut next) = (wide(), 30);
            fit_info(&mut info, &mut next, room, 0);
            assert!(used(&info, next) <= room || (next, info.author, info.spark) == (10, 0, 2), "{room}");
            if info.author < 10 {
                assert!(next <= 12 && info.label == 0 && info.spark == 2, "{room}: the creator shrinks after the rest");
            }
        }
        // The lane view's least: a held lane's indent, the repository's start and the next action's.
        let (mut info, mut next) = (wide(), 40);
        fit_info(&mut info, &mut next, 20, 2 + HELD_REPO_MIN + 1 + LANE_NEXT_MIN);
        assert_eq!((next, info.author, info.spark), (18, 0, 2));
    }

    /// A lane's name is cut for its note, as far as the note needs: a short note leaves it whole when both fit.
    #[test]
    fn a_lane_s_name_gives_way_to_its_note() {
        let app = App::new(
            crate::config::Config::default(),
            Theme::new(crate::theme::Mode::Dark, "cyan", true, false),
            crate::keys::Keymap::default(),
        );
        let held = |lane: &str, note: &str| Pr {
            hold: Some(Hold { note: Some(note.into()), since: None, lane: Some(lane.into()) }),
            ..Pr::default()
        };
        let cell = |pr: &Pr, room| next_cell(&app, pr, room).into_iter().map(|(s, _)| s).collect::<String>();
        assert_eq!(cell(&held("Release", "Q1"), 11), "Release: Q1");
        assert_eq!(cell(&held("Release", "after the Q1 freeze"), 14), "Rele…: after the Q1 freeze");
        assert_eq!(cell(&held("Release", "after the Q1 freeze"), 30), "Release: after the Q1 freeze");
    }

    #[test]
    fn links_are_short_inside_a_repo() {
        let from = PrRef::parse("github.com/acme/widgets#813");
        assert_eq!(link_ref(&from, "github.com/acme/widgets#823"), "#823");
        assert_eq!(link_ref(&from, "github.com/acme/api#1"), "acme/api#1");
    }
}
