//! Render snapshots: Ratatui's TestBackend and insta, on the fixtures.
//!
//! Text snapshots cover the layouts (80×24, 120×40, 160×45) and the screens; style snapshots
//! cover the themes (dark, light, NO_COLOR) as runs of styled cells.

use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use gh_pr_review_dash::app::App;
use gh_pr_review_dash::cli::Source;
use gh_pr_review_dash::config::Config;
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::model::parse_time;
use gh_pr_review_dash::theme::{Mode, Theme};
use gh_pr_review_dash::ui;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use ratatui::buffer::{Buffer, CellWidth};
use ratatui::style::{Color, Modifier};
use std::fmt::Write;
use std::path::PathBuf;

struct Opts {
    mode: Mode,
    color: bool,
    ascii: bool,
}

const DARK: Opts = Opts { mode: Mode::Dark, color: true, ascii: false };

fn fixtures() -> Source {
    Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures")))
}

fn app(o: &Opts) -> App {
    let src = fixtures();
    let status = src.status(true).unwrap();
    let mut app = App::new(Config::default(), Theme::new(o.mode, "cyan", o.color, o.ascii), Keymap::default());
    // Two minutes after the fixture was generated.
    app.now = parse_time(status.generated_at.as_deref().unwrap()).unwrap() + 120;
    let shows: Vec<_> = status.prs.iter().map(|pr| (pr.key.clone(), src.show(&pr.key, &pr.url, None))).collect();
    app.set_status(status);
    for (key, show) in shows {
        app.set_show(&key, show);
    }
    // The CLI's default model, as the worker reads it at start; the shepherd's drafts.
    app.default_model_read(src.default_model());
    app.set_inbox(src.inbox());
    app
}

/// A config with the fixtures' lanes, as `:lanes` reads them (Docs held, Proxy empty), in a folder of `name`'s.
fn lanes_config(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("gprd-render-{name}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("config.json");
    std::fs::write(
        &path,
        r#"{"lanes": [
  {"name": "Widget export", "prs": ["github.com/acme/widgets#813", "github.com/acme/widgets#823"]},
  {"name": "Audit log", "prs": ["github.com/acme/api#512", "github.com/acme/api#486"]},
  {"name": "Docs", "prs": ["github.com/acme/docs#142"], "hold": {"note": "after the Q1 freeze", "since": "2026-11-20"}},
  {"name": "Proxy", "prs": []}
]}
"#,
    )
    .unwrap();
    path
}

/// Keys, each followed by the worker's answer to a read of the lanes it asked for (`:lanes`).
fn press_read(app: &mut App, keys: &str) {
    use gh_pr_review_dash::app::{Effect, WorkerMsg};
    for c in keys.chars() {
        press(app, &c.to_string());
        for effect in std::mem::take(&mut app.effects) {
            match effect {
                Effect::Lanes(req) => {
                    let result = gh_pr_review_dash::organize_app::lanes_work(&req);
                    app.on_worker(WorkerMsg::Lanes { id: req.id, result });
                }
                other => app.effects.push(other),
            }
        }
    }
}

fn press(app: &mut App, keys: &str) {
    for c in keys.chars() {
        let ev = match c {
            '\n' => KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE),
            '\x1b' => KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE),
            '\t' => KeyEvent::new(KeyCode::Tab, KeyModifiers::NONE),
            c => KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE),
        };
        app.handle_key(ev);
    }
}

/// Selects widgets#813 (14 rounds, Churning, superseded by #823): the last row of the second group, widgets.
const ON_813: &str = "]jjj";

fn render(app: &mut App, w: u16, h: u16) -> Buffer {
    app.size = (w, h);
    let mut term = Terminal::new(TestBackend::new(w, h)).unwrap();
    // Twice: the first frame settles scroll positions that depend on the layout.
    term.draw(|f| ui::draw(f, app)).unwrap();
    term.draw(|f| ui::draw(f, app)).unwrap();
    term.backend().buffer().clone()
}

fn text(buf: &Buffer) -> String {
    let mut out = String::new();
    for y in 0..buf.area.height {
        let mut line = String::new();
        let mut skip = 0;
        for x in 0..buf.area.width {
            if skip > 0 {
                skip -= 1;
                continue;
            }
            let sym = buf[(x, y)].symbol();
            line.push_str(sym);
            skip = unicode_width::UnicodeWidthStr::width(sym).saturating_sub(1);
        }
        out.push_str(line.trim_end());
        out.push('\n');
    }
    out
}

#[test]
fn the_unread_turn_dot_uses_the_theme_accent_and_has_an_ascii_fallback() {
    for (opts, symbol, fg) in [
        (DARK, "•", Color::Cyan),
        (Opts { mode: Mode::Light, color: true, ascii: false }, "•", Color::Indexed(30)),
        (Opts { mode: Mode::Dark, color: false, ascii: true }, "*", Color::Reset),
    ] {
        let mut app = app(&opts);
        let mut status = app.status.clone().unwrap();
        status.prs.iter_mut().find(|p| p.key.ends_with("#823")).unwrap().turn.event = Some("new review".into());
        app.turn_reads = gh_pr_review_dash::turn_reads::TurnReads::new(Some(Default::default()));
        app.set_status(status);
        let buf = render(&mut app, 80, 24);
        let text = text(&buf);
        // In the row's indent, a column before the stage (#823 has nothing else to mark).
        let (y, x) = text
            .lines()
            .enumerate()
            .find_map(|(y, line)| {
                let i = line.find(symbol).filter(|i| line.find("#823").is_some_and(|n| i < &n))?;
                Some((y as u16, unicode_width::UnicodeWidthStr::width(&line[..i]) as u16))
            })
            .unwrap();
        assert_eq!(x, 3, "the dot starts the row's indent");
        assert_eq!(buf[(x, y)].symbol(), symbol);
        assert_eq!(buf[(x, y)].fg, fg);
    }
}

fn color_name(c: Color) -> String {
    match c {
        Color::Reset => "-".into(),
        Color::Indexed(i) => format!("#{i}"),
        other => format!("{other:?}"),
    }
}

/// One line per run of cells with the same non-default style: `y x0-x1 fg bg mods "text"`.
fn styles(buf: &Buffer) -> String {
    let mut out = String::new();
    for y in 0..buf.area.height {
        let mut x = 0;
        while x < buf.area.width {
            let c = &buf[(x, y)];
            let key = (c.fg, c.bg, c.modifier);
            let start = x;
            let mut s = String::new();
            while x < buf.area.width && {
                let d = &buf[(x, y)];
                (d.fg, d.bg, d.modifier) == key
            } {
                s.push_str(buf[(x, y)].symbol());
                x += 1;
            }
            if key != (Color::Reset, Color::Reset, Modifier::empty()) && !s.trim().is_empty() {
                let mods = if key.2.is_empty() { "-".to_string() } else { format!("{:?}", key.2) };
                let mods = mods.replace("Modifier(", "").replace(')', "");
                writeln!(
                    out,
                    "{y:>2} {start:>3}-{:<3} {} {} {mods} {:?}",
                    x - 1,
                    color_name(key.0),
                    color_name(key.1),
                    s.trim_end()
                )
                .unwrap();
            }
        }
    }
    out
}

// ── layouts ────────────────────────────────────────────────────────────────

#[test]
fn wide_160x45() {
    let mut app = app(&DARK);
    press(&mut app, ON_813);
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn stacked_120x40() {
    let mut app = app(&DARK);
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

#[test]
fn narrow_80x24_list() {
    let mut app = app(&DARK);
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// A row keeps its stage cell, its number and the start of its next action, at 80 columns and narrower, with a long
/// repository name and number.
#[test]
fn narrow_list_keeps_the_stage_number_and_next_action() {
    let mut app = app(&DARK);
    let status = app.status.as_mut().unwrap();
    let pr = status.prs.iter_mut().find(|pr| pr.key == "github.com/acme/api#504").unwrap();
    pr.key = "github.com/acme/long-repository-name#1234567".into();
    app.rebuild();
    let out = text(&render(&mut app, 48, 24));
    assert!(out.lines().any(|l| l.contains("NOW  #1234567 Review")), "{out}");
    assert!(out.lines().any(|l| l.contains("long-repository-name") && l.contains("1 NOW")), "{out}");
    for w in [80, 60] {
        let mut app = self::app(&DARK);
        // Every row on screen: G shows the end.
        for keys in ["", "G"] {
            press(&mut app, keys);
            let out = text(&render(&mut app, w, 24));
            let status = app.status.as_ref().unwrap();
            for pr in &status.prs {
                let number = format!("#{}", pr.pr_ref().number);
                let Some(line) = out.lines().find(|l| l.split_whitespace().any(|word| word == number)) else {
                    continue;
                };
                // On hold: the hold's note instead.
                let verb: String = if pr.is_held() { String::new() } else { pr.verb().chars().take(5).collect() };
                let cell = format!("{:<4}", pr.stage().name());
                assert!(line.contains(&cell) && line.contains(&verb), "{w}: {}: {line}", pr.key);
            }
        }
    }
}

#[test]
fn narrow_80x24_detail_full_screen() {
    let mut app = app(&DARK);
    app.size = (80, 24);
    // widgets#823, the second group's first row.
    press(&mut app, "]\n");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

#[test]
fn ascii_120x40() {
    let mut app = app(&Opts { mode: Mode::Dark, color: true, ascii: true });
    press(&mut app, ON_813);
    let out = text(&render(&mut app, 120, 40));
    // Only text that comes from the CLI's JSON may hold non-ASCII characters.
    let data = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/status.json")).unwrap();
    let stray: String = out.chars().filter(|c| !c.is_ascii() && !data.contains(*c)).collect();
    assert!(stray.is_empty(), "non-ASCII output with --ascii: {stray:?}\n{out}");
    insta::assert_snapshot!(out);
}

// ── the repository view ────────────────────────────────────────────────────

/// The end of the list: the last repositories, then ON HOLD (a PR held by itself, one through its lane).
#[test]
fn repository_view_end_80x24() {
    let mut app = app(&DARK);
    press(&mut app, "G");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `i`: the label, creator, rounds, sparkline and flags on each row, within the list pane with the start of the title.
#[test]
fn repository_view_info_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("i{ON_813}"));
    let out = text(&render(&mut app, 160, 45));
    // The list pane, left of the detail: each row keeps its creator, its flags and the start of its title.
    let list = |number: &str| {
        let mut rows = out.lines().map(|l| l.split('│').nth(1).unwrap_or_default());
        rows.find(|row| row.contains(number)).unwrap_or_else(|| panic!("{number}\n{out}")).to_string()
    };
    let row = list("#813 ");
    assert!(row.contains("@mira-dev") && row.contains("stuck,big") && row.contains("Rework"), "{row}");
    let row = list("#823 ");
    assert!(row.contains("@mira-dev") && row.contains("⚑big Streaming"), "{row}");
    insta::assert_snapshot!(out);
}

/// `i`, with a long repository on hold: it gives way to its note, cut to its start, the note's start kept, after its
/// lane's name for a PR held through its lane.
#[test]
fn repository_view_info_long_held_repository_160x45() {
    let mut app = app(&DARK);
    let mut status = app.status.clone().unwrap();
    let pr = status.prs.iter_mut().find(|p| p.key == "github.com/acme/cli#91").unwrap();
    pr.key = "github.com/acme/design-systems#91".into();
    pr.url = "https://github.com/acme/design-systems/pull/91".into();
    app.set_status(status);
    press(&mut app, &format!("i{ON_813}"));
    let out = text(&render(&mut app, 160, 45));
    let row = out.lines().map(|l| l.split('│').nth(1).unwrap_or_default()).find(|row| row.contains("#91 ")).unwrap();
    assert!(row.contains("design…") && row.contains("#91 after"), "{row}\n{out}");
    // Held through its lane: the lane's name, cut if need be, and the start of its note.
    let row = out.lines().map(|l| l.split('│').nth(1).unwrap_or_default()).find(|row| row.contains("#142 ")).unwrap();
    assert!(row.contains("Docs: after"), "{row}\n{out}");
    insta::assert_snapshot!(out);
}

/// The age after the next action is the stage's, when the CLI tells when it began (`next.since`), for a draft or a
/// stage older than a week; none when `since` is `null`, nor with an older CLI (no `next`), whatever `updated_at`.
#[test]
fn the_stage_age_only_from_next_since() {
    let row = |since: Option<&str>, next: bool| {
        let mut app = app(&DARK);
        let status = app.status.as_mut().unwrap();
        let pr = status.prs.iter_mut().find(|p| p.key == "github.com/acme/cli#88").unwrap();
        pr.updated_at = Some("2026-10-01T09:12:00Z".into());
        match (next, &mut pr.next) {
            (true, Some(n)) => n.since = since.map(String::from),
            _ => pr.next = None,
        }
        // Only it on screen.
        app.filter = "88".into();
        app.rebuild();
        let out = text(&render(&mut app, 120, 40));
        out.lines().find(|l| l.contains("#88 ")).unwrap().to_string()
    };
    assert!(row(Some("2026-10-01T09:12:00Z"), true).contains("Waiting on others · 8w"));
    assert!(!row(Some("2026-11-25T09:12:00Z"), true).contains(" · "), "a recent stage");
    let unknown = row(None, true);
    assert!(unknown.contains("Waiting on others") && !unknown.contains(" · "), "{unknown}");
    let old_cli = row(None, false);
    assert!(old_cli.contains("you commented in round 2") && !old_cli.contains(" · "), "{old_cli}");
}

/// Two groups folded (`z`): their headers keep their counts; the cursor on the second's.
#[test]
fn repository_view_folded_80x24() {
    let mut app = app(&DARK);
    press(&mut app, "z]z");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `--ascii` and `NO_COLOR`: the stage cells say their names, the headers' counts too, without the dots.
#[test]
fn repository_view_ascii_no_color_80x24() {
    let mut app = app(&Opts { mode: Mode::Dark, color: false, ascii: true });
    press(&mut app, "Gz");
    let buf = render(&mut app, 80, 24);
    let out = text(&buf);
    let data = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/status.json")).unwrap();
    let stray: String = out.chars().filter(|c| !c.is_ascii() && !data.contains(*c)).collect();
    assert!(stray.is_empty(), "non-ASCII output with --ascii: {stray:?}\n{out}");
    insta::assert_snapshot!(out);
}

/// The stage cells' styles at 80 columns: NOW and HAND bold, WAIT gray; dark, light and `NO_COLOR` (bold only).
#[test]
fn repository_view_styles_80x24() {
    for (name, opts) in [
        ("dark", DARK),
        ("light", Opts { mode: Mode::Light, color: true, ascii: false }),
        ("no_color", Opts { mode: Mode::Dark, color: false, ascii: false }),
    ] {
        let mut app = app(&opts);
        insta::assert_snapshot!(format!("repository_view_styles_{name}_80x24"), styles(&render(&mut app, 80, 24)));
    }
}

/// `H` on a PR: the note's input.
#[test]
fn hold_note_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
    press(&mut app, &format!("{ON_813}Hafter the storage migration"));
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `H` on a PR held through its lane: the confirm to take the lane off hold.
#[test]
fn lane_unhold_dialog_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
    press(&mut app, "GH");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

// ── the lane view ──────────────────────────────────────────────────────────

/// `v`: the lanes in the config's order (Proxy, empty, too), then NO LANE; each row its repository before the number.
/// The cursor on the first lane's header.
#[test]
fn lane_view_80x24() {
    let mut app = app(&DARK);
    press(&mut app, "vgg");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// The lane view wide, on widgets#813, with its detail; the header line says the view.
#[test]
fn lane_view_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}v"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// The end of the lane view: ON HOLD, the held lane Docs first (a sub-header with its note, its PR indented under
/// it), then the PR held on its own. The cursor on the held lane's header, its detail a hint.
#[test]
fn lane_view_held_lane_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "vG[");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// `--ascii` and `NO_COLOR` in the lane view, a lane folded.
#[test]
fn lane_view_ascii_no_color_80x24() {
    let mut app = app(&Opts { mode: Mode::Dark, color: false, ascii: true });
    press(&mut app, "vggzG");
    let out = text(&render(&mut app, 80, 24));
    let data = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/status.json")).unwrap();
    let stray: String = out.chars().filter(|c| !c.is_ascii() && !data.contains(*c)).collect();
    assert!(stray.is_empty(), "non-ASCII output with --ascii: {stray:?}\n{out}");
    insta::assert_snapshot!(out);
}

/// The lane view's styles: the view's name in the accent, the headers, the sub-header.
#[test]
fn lane_view_styles_dark_80x24() {
    let mut app = app(&DARK);
    press(&mut app, "vG");
    insta::assert_snapshot!(styles(&render(&mut app, 80, 24)));
}

/// `i` in the lane view: the repository before the number stays, the info columns give way (80 columns) as by
/// repository, the title keeps its room; a held lane's indented rows line up.
#[test]
fn lane_view_info() {
    for (w, h) in [(80, 24), (160, 45)] {
        let mut app = app(&DARK);
        press(&mut app, "viG");
        insta::assert_snapshot!(format!("lane_view_info_{w}x{h}"), text(&render(&mut app, w, h)));
    }
}

/// At 60 columns, a filter being typed keeps its query and caret on the counts line, three columns after the counts:
/// the view's name goes first, then the query keeps its end.
#[test]
fn the_filter_wins_over_the_view_name_when_narrow() {
    let line = |app: &mut App| text(&render(app, 60, 20)).lines().nth(1).unwrap().to_string();
    let mut app = app(&DARK);
    assert!(line(&mut app).contains("/ filter"), "{}", line(&mut app));
    press(&mut app, "/'cli");
    let l = line(&mut app);
    assert!(l.contains("/ 'cli▏"), "{l}");
    press(&mut app, "abcdefghijklmnopqrstuvwxyz");
    let l = line(&mut app);
    assert!(l.contains("/ …") && l.contains("vwxyz▏") && !l.contains("by repository"), "{l}");
    assert!(l.contains("HOLD 0   "), "three columns after the counts: {l}");
    // Kept (enter): the end of the query, and esc's hint.
    press(&mut app, "\n");
    let l = line(&mut app);
    assert!(l.contains("vwxyz  esc clears"), "{l}");
}

/// The left button down on the line that holds `from`, then moved to the one that holds `to`, the screen drawn after
/// each, as the event loop draws it.
fn drag_over(app: &mut App, w: u16, h: u16, from: &str, to: &str) -> String {
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    // A config file to edit: else the drag would not start (`lanes_editable`). Nothing is written before the release.
    app.config_path = Some(PathBuf::from("/nonexistent/gh-pr-review/config.json"));
    let line_of = |frame: &str, needle: &str| frame.lines().position(|l| l.contains(needle)).unwrap() as u16;
    let event = |kind, y| MouseEvent { kind, column: 10, row: y, modifiers: KeyModifiers::NONE };
    let frame = text(&render(app, w, h));
    app.handle_mouse(event(MouseEventKind::Down(MouseButton::Left), line_of(&frame, from)));
    let frame = text(&render(app, w, h));
    app.handle_mouse(event(MouseEventKind::Drag(MouseButton::Left), line_of(&frame, to)));
    text(&render(app, w, h))
}

/// Dragging widgets#813 (the mouse, in the lane view) over Proxy's header: its row marked, a line under the header
/// says where it goes, the footer what releasing does.
#[test]
fn lane_drag_80x24() {
    let mut app = app(&DARK);
    press(&mut app, "v");
    insta::assert_snapshot!(drag_over(&mut app, 80, 24, "widgets #813", "Proxy "));
}

/// The same in `--ascii` and `NO_COLOR`, over a row of NO LANE.
#[test]
fn lane_drag_ascii_no_color_80x24() {
    let mut app = app(&Opts { mode: Mode::Dark, color: false, ascii: true });
    press(&mut app, "v");
    let out = drag_over(&mut app, 80, 24, "widgets #813", "#331");
    assert!(out.chars().all(|c| c.is_ascii() || c == '\n'), "{out}");
    insta::assert_snapshot!(out);
}

/// `L` on widgets#813: the lanes (its own and the held one say so), "No lane", "New lane…"; then a query.
#[test]
fn lane_picker_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
    press(&mut app, &format!("{ON_813}L"));
    insta::assert_snapshot!("lane_picker_80x24", text(&render(&mut app, 80, 24)));
    press(&mut app, "lg");
    insta::assert_snapshot!("lane_picker_query_80x24", text(&render(&mut app, 80, 24)));
}

/// `L`, "New lane…": the name, the query to start with.
#[test]
fn lane_picker_new_lane_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
    press(&mut app, &format!("{ON_813}LStorage v2"));
    app.handle_key(KeyEvent::new(KeyCode::Down, KeyModifiers::NONE));
    press(&mut app, "\n");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `:lanes` before the worker read the lanes: "reading…", nothing to edit.
#[test]
fn lanes_modal_reading_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(lanes_config("lanes-reading"));
    press(&mut app, ":lanes\n");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `:lanes` after an edit whose read back failed: the list as it was, said stale; nothing to edit.
#[test]
fn lanes_modal_stale_80x24() {
    use gh_pr_review_dash::app::{Effect, WorkerMsg};
    let mut app = app(&DARK);
    app.config_path = Some(lanes_config("lanes-stale"));
    press_read(&mut app, ":lanes\nJ");
    let Some(Effect::Organize(req)) = app.effects.pop() else { panic!("{:?}", app.effects) };
    let result = Ok(gh_pr_review_dash::organize::Outcome {
        lines: vec!["Lane Widget export moved to position 2".into()],
        changed: true,
    });
    app.on_worker(WorkerMsg::Organize { id: req.id, op: req.op, result, lanes: Err("config.json: busy".into()) });
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `:lanes`, `J` waiting for its answer: "saving…" instead of the keys, the list as the file still has it.
#[test]
fn lanes_modal_saving_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(lanes_config("lanes-saving"));
    press_read(&mut app, ":lanes\nJ");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

/// `:lanes`: the lanes in the config's order, as the file has them, each the number of PRs it lists and whether it is on
/// hold; then a rename's input and a delete's confirm.
#[test]
fn lanes_modal_120x40() {
    let mut app = app(&DARK);
    app.config_path = Some(lanes_config("lanes-modal"));
    press_read(&mut app, ":lanes\nj");
    insta::assert_snapshot!("lanes_modal_120x40", text(&render(&mut app, 120, 40)));
    press(&mut app, "r v2");
    insta::assert_snapshot!("lanes_modal_rename_80x24", text(&render(&mut app, 80, 24)));
    press(&mut app, "\x1bjjd");
    insta::assert_snapshot!("lanes_modal_delete_80x24", text(&render(&mut app, 80, 24)));
}

/// `H` on a lane's header: the lane's note.
#[test]
fn lane_hold_note_80x24() {
    let mut app = app(&DARK);
    app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
    press(&mut app, "vgg]Hafter the audit");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

// ── detail tabs and overlays ───────────────────────────────────────────────

#[test]
fn rounds_tab_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}\n2G"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn pr_detail_reserves_two_title_rows_in_each_layout() {
    let long = "feat(replica): Route egress page documents through the bridge layer and preserve original URLs across regional rollouts and retries";
    for (w, h) in [(140, 24), (120, 40), (80, 24)] {
        let mut app = app(&DARK);
        app.size = (w, h);
        press(&mut app, "\n2");
        let key = app.selected.clone().unwrap();
        let set_title = |app: &mut App, title: &str| {
            app.status.as_mut().unwrap().prs.iter_mut().find(|p| p.key == key).unwrap().title = title.into();
        };
        let header = |app: &mut App| {
            let buf = render(app, w, h);
            let area = app.mouse.detail.unwrap();
            (area.y..area.y + 4)
                .map(|y| {
                    (area.x..area.right()).map(|x| buf[(x, y)].symbol()).collect::<String>().trim_end().to_string()
                })
                .collect::<Vec<_>>()
        };

        set_title(&mut app, "Short title");
        let short = header(&mut app);
        assert_eq!(short[0], "acme/api#504");
        assert_eq!(short[1], "Short title");
        assert_eq!(short[2], "");
        assert!(short[3].contains("2 Rounds"));

        set_title(&mut app, long);
        let wrapped = header(&mut app);
        assert_eq!(wrapped[0], short[0]);
        assert_eq!(format!("{} {}", wrapped[1], wrapped[2]), long);
        assert_eq!(wrapped[3], short[3]);

        // Ratatui gives halfwidth sound marks their own cell. The trailing Z wraps instead of being clipped.
        let columns = app.mouse.detail.unwrap().width as usize;
        let katakana = "ｶﾞ";
        let full_row = format!("{}{katakana}", "A".repeat(columns - usize::from(katakana.cell_width())));
        set_title(&mut app, &format!("{full_row}Z"));
        let wrapped = header(&mut app);
        assert_eq!(wrapped[1], full_row);
        assert_eq!(wrapped[2], "Z");
    }
}

#[test]
fn overview_does_not_pair_a_zero_round_detail_with_the_first_rounds_label() {
    use gh_pr_review_dash::app::{Effect, WorkerMsg};
    use gh_pr_review_dash::model::{parse_show, parse_status};
    use std::time::{Duration, Instant};

    let mut app = app(&DARK);
    let key = "github.com/acme/api#504";
    let status = |label: &str, rounds: &str| {
        parse_status(&format!(r#"{{"schema":1,"prs":[{{"key":"{key}","label":"{label}","rounds":{rounds}}}]}}"#))
            .unwrap()
    };
    app.set_status(status("new", "[]"));
    let show = |rounds: &str, label: &str| {
        parse_show(&format!(r#"{{"schema":1,"key":"{key}","rounds":{rounds},"decision":{{"label":{label}}}}}"#))
            .unwrap()
    };
    app.set_show(key, Ok(show("[]", "null")));
    let loop_line = |s: &str| {
        s.lines()
            .find_map(|l| l.split_once("Loop ").map(|(_, value)| value.trim_end_matches('│').trim()))
            .unwrap()
            .to_string()
    };
    assert!(loop_line(&text(&render(&mut app, 160, 45))).ends_with("New · 0 rounds"));

    // Status comes back first: the detail is still the old, empty one.
    let after = status("early", r#"[{"round":1,"blocking":3}]"#);
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(after) });
    let updating = text(&render(&mut app, 160, 45));
    assert!(updating.contains("⟳ updating"), "{updating}");
    assert_eq!(loop_line(&updating), "0 rounds");

    app.request_show(Instant::now(), Duration::ZERO);
    let Some(Effect::LoadShow(req)) = app.effects.last().cloned() else { panic!("no detail read") };
    let result = Ok(show(r#"[{"round":1,"counts":{"open_blocking":3}}]"#, r#""early""#));
    app.on_worker(WorkerMsg::Show { id: req.id, key: req.key, result });
    let current = text(&render(&mut app, 160, 45));
    assert!(loop_line(&current).ends_with("Early · 1 round · blocking 3"), "{current}");
}

#[test]
fn round_review_markdown_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}\n2G\n"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn findings_tab_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}3"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn unknown_counts_rounds_tab_160x45() {
    let mut app = app(&DARK);
    // cli#88 (the fifth group's): round 2's record failed, so its counts are unknown (`?`, never 0) and its list is
    // gone.
    press(&mut app, "]]]]\n2G");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn unknown_counts_round_review_160x45() {
    let mut app = app(&DARK);
    // cli#88, the fifth group's.
    press(&mut app, "]]]]\n2G\n");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn dropped_findings_list_160x45() {
    let mut app = app(&DARK);
    // cli#88, the fifth group's.
    press(&mut app, "]]]]\n3");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn threads_tab_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "jj4");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// The Shepherd tab: the PR's draft, as the inbox shows it (api#504's follow-ups issue).
#[test]
fn shepherd_tab_120x40() {
    let mut app = app(&DARK);
    press(&mut app, "5");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

/// widgets#813's loop-check comment, the detail focused: the drafts' keys in the footer.
#[test]
fn shepherd_tab_focused_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}5\t"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// A PR without drafts: what `s` does.
#[test]
fn shepherd_tab_empty_120x40() {
    let mut app = app(&DARK);
    press(&mut app, "jj5");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

// ── the shepherd's inbox ───────────────────────────────────────────────────

#[test]
fn inbox_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "I");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// The text below the list; the second draft, an issue: its title, its body, then the comment that links it.
#[test]
fn inbox_follow_ups_120x40() {
    let mut app = app(&DARK);
    press(&mut app, "Ij");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

/// Narrow: the list, then enter shows the text full screen; esc goes back to the list, esc again to the dashboard.
#[test]
fn inbox_80x24() {
    let mut app = app(&DARK);
    app.size = (80, 24);
    press(&mut app, "I");
    insta::assert_snapshot!("inbox_80x24_list", text(&render(&mut app, 80, 24)));
    press(&mut app, "\n");
    insta::assert_snapshot!("inbox_80x24_text", text(&render(&mut app, 80, 24)));
    press(&mut app, "\x1b");
    assert!(!app.inbox.on_text() && app.view == gh_pr_review_dash::app::View::Inbox);
    press(&mut app, "\x1b");
    assert_eq!(app.view, gh_pr_review_dash::app::View::Dashboard);
}

#[test]
fn inbox_empty_120x40() {
    let mut app = app(&DARK);
    app.set_inbox(gh_pr_review_dash::model::parse_inbox(r#"{"schema":1,"proposals":[]}"#).map_err(|e| e.to_string()));
    press(&mut app, "I");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
    app.size = (80, 24);
    insta::assert_snapshot!("inbox_empty_80x24", text(&render(&mut app, 80, 24)));
}

/// An inbox that can't be read: its error in the view, and the drafts read before stay.
#[test]
fn inbox_errors() {
    let mut app = app(&DARK);
    press(&mut app, "I");
    app.set_inbox(Err("shepherd inbox --json: exited with code 1: The shepherd is off".into()));
    let screen = text(&render(&mut app, 160, 45));
    assert!(screen.contains("could not read the inbox again, showing the last one: shepherd inbox"), "{screen}");
    assert!(screen.contains("widgets#813"), "{screen}");
    let mut fresh = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
    fresh.set_inbox(Err("boom".into()));
    press(&mut fresh, "I");
    assert!(text(&render(&mut fresh, 80, 24)).contains("could not read the inbox: boom"));
}

/// `A`: the draft's target, account, action and exact text (its marker and footer too), then the command. Short: all
/// of it shows, Approve selected.
#[test]
fn approve_dialog_160x45() {
    let mut app = app(&DARK);
    app.cli = Some(vec!["gh".into(), "pr-review".into()]);
    press(&mut app, "IA");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
    assert!(app.dialog_view.seen_all);
}

/// Long: the text scrolls above the buttons, which always show; Approve waits until the end has been on screen.
#[test]
fn approve_dialog_long_80x24() {
    let mut app = app(&DARK);
    app.cli = Some(vec!["gh".into(), "pr-review".into()]);
    app.size = (80, 24);
    press(&mut app, "IjA");
    insta::assert_snapshot!("approve_dialog_long_80x24_top", text(&render(&mut app, 80, 24)));
    assert!(!app.dialog_view.seen_all);
    press(&mut app, "\n");
    assert!(app.dialog.is_some(), "not read to the end: not approved");
    for _ in 0..20 {
        press(&mut app, "j");
        render(&mut app, 80, 24);
    }
    insta::assert_snapshot!("approve_dialog_long_80x24_end", text(&render(&mut app, 80, 24)));
    assert!(app.dialog_view.seen_all);
}

/// A 90-line draft at 80×24: `G` (or `End`) shows its end at once, but the rows between were never drawn: Approve is
/// not taken, whether a frame is drawn before `enter` or not. Paging through it, each page drawn: it is.
#[test]
fn approve_needs_every_row_drawn_80x24() {
    use gh_pr_review_dash::app::Effect;
    let body: Vec<String> = (1..=90).map(|i| format!("line {i} of the draft")).collect();
    let preview =
        serde_json::json!([{"kind": "comment", "target": "github.com/acme/widgets#813", "body": body.join("\n")}]);
    let inbox = format!(
        r#"{{"schema":1,"proposals":[{{"id":"w-1","key":"github.com/acme/widgets#813","action":"comment.loop-check",
        "state":"pending","account":{{"host":"github.com","user":"me"}},"reason":"why","risk":"low","revision":"r90",
        "preview":{preview}}}]}}"#
    );
    let approved = |app: &App| app.effects.iter().any(|e| matches!(e, Effect::Shepherd(_)));
    for frame_between in [false, true] {
        let mut app = app(&DARK);
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app.size = (80, 24);
        app.set_inbox(Ok(gh_pr_review_dash::model::parse_inbox(&inbox).unwrap()));
        press(&mut app, "IA");
        render(&mut app, 80, 24);
        press(&mut app, "G");
        if frame_between {
            let out = text(&render(&mut app, 80, 24));
            assert!(out.contains("line 90 of the draft") && !out.contains("line 40 of"), "{out}");
        }
        press(&mut app, "\n");
        assert!(app.dialog.is_some() && !approved(&app), "frame between: {frame_between}");
        assert_eq!(app.message.as_ref().unwrap().text, "Read the whole dialog first: j or ↓ scrolls it");
        // From the top, page by page.
        app.dialog_view.scroll = 0;
        render(&mut app, 80, 24);
        let mut pages = 0;
        while !app.dialog_view.seen_all && pages < 40 {
            press(&mut app, " ");
            render(&mut app, 80, 24);
            pages += 1;
        }
        assert!(pages > 2, "{pages}");
        press(&mut app, "\n");
        assert!(app.dialog.is_none() && approved(&app), "frame between: {frame_between}");
    }
}

/// From the Shepherd tab: the PR's draft.
#[test]
fn approve_from_the_shepherd_tab() {
    let mut app = app(&DARK);
    app.cli = Some(vec!["gh".into(), "pr-review".into()]);
    press(&mut app, &format!("{ON_813}5A"));
    let screen = text(&render(&mut app, 120, 40));
    assert!(screen.contains("Approve the shepherd's draft for widgets#813"), "{screen}");
    assert!(screen.contains("gh pr-review shepherd approve widgets-813-261126T084000 --revision"), "{screen}");
}

/// `X`: the reason's input over the inbox, and what rejecting does.
#[test]
fn reject_input_120x40() {
    let mut app = app(&DARK);
    app.cli = Some(vec!["gh".into(), "pr-review".into()]);
    press(&mut app, "IjX");
    press(&mut app, "after the release");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

#[test]
fn reject_input_80x24() {
    let mut app = app(&DARK);
    app.cli = Some(vec!["gh".into(), "pr-review".into()]);
    app.size = (80, 24);
    press(&mut app, "IX");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

#[test]
fn missing_detail_80x24() {
    let mut app = app(&DARK);
    app.size = (80, 24);
    // infra#57 (the third group's) has no show fixture: the detail shows the error, the rest still works.
    press(&mut app, "]]\n");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

#[test]
fn help_overlay_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}?"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

/// The help lists the drafts' keys, the inbox and the shepherd, as bound.
#[test]
fn help_lists_the_shepherd_keys() {
    let app = app(&DARK);
    let lines: Vec<String> = ui::help::lines(&app).iter().map(|l| l.to_string()).collect();
    let at = lines.iter().position(|l| l == "Shepherd drafts").expect("the drafts' area");
    for (key, title) in [("A", "Approve the draft"), ("E", "Edit the draft"), ("X", "Reject the draft")] {
        assert!(lines[at..].iter().any(|l| l.starts_with(key) && l.ends_with(title)), "{key}: {lines:?}");
    }
    assert!(lines.iter().any(|l| l.starts_with("I ") && l.ends_with("Shepherd inbox")));
    assert!(lines.iter().any(|l| l.starts_with("s ") && l.ends_with("Run the shepherd")));
}

#[test]
fn palette_and_filter_120x40() {
    let mut app = app(&DARK);
    press(&mut app, "/api\n:tab");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

/// The footer counts the review worktrees `gh pr-review gc` would clean up: a number, `?` when status could not tell
/// (`null`, never 0), nothing when there are none.
#[test]
fn gc_candidates_in_the_footer() {
    let footer = |gc: Option<u32>| {
        let mut app = app(&DARK);
        app.status.as_mut().unwrap().gc_candidates = gc;
        let out = text(&render(&mut app, 120, 40));
        out.lines().nth(38).unwrap().to_string()
    };
    assert!(footer(Some(3)).ends_with("gc: 3 worktrees │"), "{}", footer(Some(3)));
    assert!(footer(Some(1)).ends_with("gc: 1 worktree │"), "{}", footer(Some(1)));
    assert!(footer(None).ends_with("gc: ? worktrees │"), "{}", footer(None));
    assert!(!footer(Some(0)).contains("gc:"), "{}", footer(Some(0)));
}

#[test]
fn gc_candidates_unknown_120x40() {
    let mut app = app(&DARK);
    app.status.as_mut().unwrap().gc_candidates = None;
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

/// A status refresh keeps the review on screen, and where the reader is in it, while the detail is read again; when
/// that fails, the review stays, marked stale with the error, still at the same place.
#[test]
fn revalidating_keeps_the_review_and_its_scroll_160x45() {
    use gh_pr_review_dash::app::{Effect, WorkerMsg};
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}\n2G\n"));
    // Drawn once, so the review's length is known, then 10 lines down.
    render(&mut app, 160, 45);
    press(&mut app, "jjjjjjjjjj");
    let before = text(&render(&mut app, 160, 45));
    let scroll = app.detail.scroll;
    assert_eq!(scroll, 10);
    let status = app.status.clone().unwrap();
    app.on_worker(WorkerMsg::Status { cached: false, result: Ok(status) });
    let during = text(&render(&mut app, 160, 45));
    assert_eq!(app.detail.scroll, scroll);
    // The review's lines are the same, from the same place: below the tab line (which says when the detail is being
    // read again), down to where an error line above the footer may take a row.
    let body = |s: &str| {
        let mut lines = s.lines();
        assert!(lines.find(|l| l.contains("1 Overview  2 Rounds")).is_some());
        lines
            .skip(1)
            .take_while(|l| l.starts_with('│') && l.chars().nth(80) == Some('│'))
            .map(|l| l.chars().skip(80).collect::<String>())
            .collect::<Vec<_>>()
    };
    let before_body = body(&before);
    assert!(!before_body.is_empty());
    // When the message is drawn, it takes space from the bottom of the body.
    let assert_same_review = |s: &str| {
        let visible = body(s);
        assert!(!visible.is_empty() && before_body.starts_with(&visible), "{s}");
    };
    assert_eq!(body(&during), before_body);
    assert!(during.lines().any(|l| l.contains("5 Shepherd  ⟳ updating")), "{during}");
    app.effects.clear();
    app.request_show(std::time::Instant::now(), std::time::Duration::ZERO);
    let Some(Effect::LoadShow(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
    app.on_worker(WorkerMsg::Show { id: req.id, key: req.key, result: Err("show: timed out after 90s".into()) });
    let after = text(&render(&mut app, 160, 45));
    assert_eq!(app.detail.scroll, scroll);
    assert_same_review(&after);
    insta::assert_snapshot!(after);
}

/// The header leaves the model out below 100 columns, however short the line is: with one healthy account and a
/// model of three letters too. From 100 columns it shows (control).
#[test]
fn narrow_header_has_no_model() {
    let mut app = app(&DARK);
    app.config.model = Some("a/b".into());
    let status = app.status.as_mut().unwrap();
    status.accounts.truncate(1);
    status.accounts[0].ok = true;
    for (w, shown) in [(80, false), (99, false), (100, true), (120, true)] {
        let screen = text(&render(&mut app, w, 24));
        let header = screen.lines().next().unwrap();
        assert!(header.contains("1 account"), "{w}: {header}");
        assert_eq!(header.contains("model a/b"), shown, "{w}: {header}");
    }
}

// ── themes ─────────────────────────────────────────────────────────────────

#[test]
fn styles_dark() {
    let mut app = app(&DARK);
    press(&mut app, ON_813);
    insta::assert_snapshot!(styles(&render(&mut app, 160, 45)));
}

#[test]
fn styles_light() {
    let mut app = app(&Opts { mode: Mode::Light, color: true, ascii: false });
    press(&mut app, ON_813);
    insta::assert_snapshot!(styles(&render(&mut app, 160, 45)));
}

#[test]
fn styles_no_color() {
    let mut app = app(&Opts { mode: Mode::Dark, color: false, ascii: false });
    press(&mut app, ON_813);
    let buf = render(&mut app, 160, 45);
    for cell in buf.content() {
        assert_eq!((cell.fg, cell.bg), (Color::Reset, Color::Reset));
    }
    insta::assert_snapshot!(styles(&buf));
}

// ── errors ─────────────────────────────────────────────────────────────────

#[test]
fn never_panics_at_any_size_tab_or_mode() {
    let sizes = [(1, 1), (10, 3), (19, 5), (20, 6), (24, 8), (40, 10), (60, 12), (99, 23), (100, 24), (139, 30)];
    let config = lanes_config("never-panics");
    // Every tab, a round's review, threads unfolded, help, palette and filter; the lane view, its folds and its inputs.
    let paths = [
        "",
        "\n1",
        "\n2",
        "\n2G\n",
        "\n3",
        "\n4\n",
        "\n5",
        "?",
        ":",
        "/x",
        "jjjj\n3",
        "G\n2",
        "x",
        "w",
        "\n3G",
        "I",
        "Ij\n",
        "I\tG",
        "v",
        "vG[",
        "vggzG",
        "vggH",
        "L",
        "Llg",
        ":lanes\n",
        ":lanes\nrx",
        ":lanes\njd",
    ];
    for (w, h) in sizes {
        for keys in paths {
            let mut app = app(&DARK);
            app.config_path = Some(config.clone());
            app.size = (w, h);
            press_read(&mut app, keys);
            render(&mut app, w, h);
            press(&mut app, "jjGkk");
            render(&mut app, w, h);
        }
    }
}

#[test]
fn schema_mismatch_shows_an_error_line_80x24() {
    use gh_pr_review_dash::app::WorkerMsg;
    let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
    app.start();
    let bad = Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/bad")));
    app.on_worker(WorkerMsg::Status { cached: true, result: bad.status(true) });
    app.on_worker(WorkerMsg::Status { cached: false, result: bad.status(false) });
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

// ── jobs ───────────────────────────────────────────────────────────────────

mod jobs {
    use super::*;
    use gh_pr_review_dash::app::{View, WorkerMsg};
    use gh_pr_review_dash::jobs::{CheckAnswer, Job, JobKind, JobRecord, JobState, Level, Toast};
    use gh_pr_review_dash::jobs_app::LogView;
    use gh_pr_review_dash::model::LoopDecision;

    /// The fixtures' app with jobs on, `gh pr-review` as the CLI: its jobs worker has no folder (one under
    /// `/dev/null` can't be made), so that nothing these tests do runs a job. The jobs are put in by hand.
    fn app(_name: &str) -> App {
        let mut app = super::app(&DARK);
        let (tx, _) = std::sync::mpsc::channel();
        app.enable_jobs(PathBuf::from("/dev/null/jobs"), vec!["gh".into(), "pr-review".into()], tx);
        app
    }

    fn job(app: &App, id: &str, pr: &str, kind: JobKind, state: JobState, ago: i64, took: Option<i64>) -> Job {
        let started_at = app.now - ago;
        Job {
            record: JobRecord {
                id: id.into(),
                kind,
                pr: format!("github.com/acme/{pr}"),
                url: String::new(),
                account: Some("me".into()),
                argv: vec!["gh".into(), "pr-review".into()],
                login: Some("me".into()),
                source_preview: None,
                started_at,
                pid: 0,
                pgid: 0,
                proc_start: None,
                stop_requested: false,
                notified: true,
                external: false,
                has_preview: false,
            },
            state,
            ended_at: took.map(|t| started_at + t),
            last_line: (state == JobState::Running).then(|| "    Pass 2/2: code review (reading the diff)".into()),
        }
    }

    /// Every state: running, queued, then finished (latest first).
    fn with_jobs(app: &mut App) {
        use JobKind::*;
        use JobState::*;
        let jobs = [
            job(app, "a", "widgets#813", Round, Running, 250, None),
            job(app, "b", "api#504", Preview, Running, 65, None),
            job(app, "c", "widgets#823", Round, Queued, 10, None),
            job(app, "d", "api#331", Round, Done, 3600, Some(420)),
            job(app, "e", "widgets#790", Round, LoopStop, 3000, Some(12)),
            job(app, "f", "api#512", Preview, NothingNew, 2900, Some(9)),
            job(app, "g", "cli#88", Round, Failed(Some(1)), 2800, Some(80)),
            job(app, "h", "api#486", Round, Failed(Some(6)), 2700, Some(600)),
            job(app, "i", "docs#142", Round, Stopped, 2600, Some(30)),
            job(app, "j", "cli#91", Preview, Lost, 2500, Some(100)),
            job(app, "k", "api#486", JobKind::Shepherd, Done, 2400, Some(40)),
        ];
        app.jobs.jobs.extend(jobs);
    }

    #[test]
    fn jobs_view_120x40() {
        let mut app = app("view");
        with_jobs(&mut app);
        press(&mut app, "Jj");
        assert_eq!(app.view, View::Jobs);
        insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
    }

    #[test]
    fn jobs_view_80x24() {
        let mut app = app("view-narrow");
        with_jobs(&mut app);
        press(&mut app, "J");
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// A job's log, full screen, following its end.
    #[test]
    fn log_view_80x24() {
        let mut app = app("log");
        with_jobs(&mut app);
        press(&mut app, "J");
        app.view = View::Log;
        let lines = (1..=40).map(|i| format!("    line {i}: reviewing src/file{i}.rs")).collect();
        app.log = Some(LogView { id: "a".into(), lines, size: 1, follow: true, ..LogView::default() });
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
        // Scrolling up leaves follow mode; F goes back to it.
        press(&mut app, "kk");
        assert!(!app.log.as_ref().unwrap().follow);
        press(&mut app, "F");
        assert!(app.log.as_ref().unwrap().follow);
    }

    /// The dashboard with jobs: counts in the header, a spinner on the PR's row (◌ for a queued one), the job's last
    /// log line in the Overview, and a toast above the footer.
    #[test]
    fn jobs_in_the_dashboard_160x45() {
        let mut app = app("dashboard");
        with_jobs(&mut app);
        press(&mut app, ON_813);
        app.push_toast(Toast {
            text: "Round 3 posted · #331 · blocking 5 (was 6) · converging".into(),
            level: Level::Good,
        });
        app.push_toast(Toast { text: "Review of #88 failed · see the log".into(), level: Level::Bad });
        insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
    }

    /// Before the stage, the first two of what marks a row: unread, a job, shepherd drafts.
    #[test]
    fn a_row_marks_the_first_two_before_its_stage() {
        let mut app = app("marks");
        with_jobs(&mut app);
        // Nothing read yet: every NOW row is unread, but a superseded one.
        app.turn_reads = gh_pr_review_dash::turn_reads::TurnReads::new(Some(Default::default()));
        let text = text(&render(&mut app, 160, 45));
        let row = |n: &str| text.lines().find(|l| l.contains(&format!(" {n} "))).unwrap().to_string();
        // Unread, a running job and drafts: the drafts give way; the title starts after the next action.
        assert!(row("#504").starts_with("│▌•⟳ NOW  #504 Review     "), "{}", row("#504"));
        assert!(!row("#504").contains('✎'), "{}", row("#504"));
        // Unread and a queued job.
        assert!(row("#823").starts_with("│ •◌ NOW  #823 "), "{}", row("#823"));
        // Superseded (never unread): a running job and drafts.
        assert!(row("#813").starts_with("│ ⟳✎ NOW  #813 "), "{}", row("#813"));
        // Unread alone, in the indent.
        assert!(row("#486").starts_with("│  • NOW  #486 "), "{}", row("#486"));
    }

    /// Two drafts: a single `✎` on the row, the count in the Overview.
    #[test]
    fn a_row_marks_drafts_without_their_count() {
        let mut app = app("drafts");
        with_jobs(&mut app);
        let mut status = app.status.clone().unwrap();
        status.prs.iter_mut().find(|p| p.key.ends_with("widgets#813")).unwrap().shepherd_pending = 2;
        app.set_status(status);
        press(&mut app, ON_813);
        let text = text(&render(&mut app, 160, 45));
        let row = text.lines().find(|l| l.contains(" #813 Run round 15 ")).unwrap();
        assert!(row.starts_with("│▌⟳✎ NOW  #813 "), "{row}");
        assert!(!row.contains("✎2"), "{row}");
        assert!(text.contains("2 drafts pending"), "{text}");
    }

    /// In ASCII, unread and a running job tell apart without styles.
    #[test]
    fn ascii_marks_tell_unread_from_a_running_job() {
        let mut app = super::app(&Opts { mode: Mode::Dark, color: false, ascii: true });
        let (tx, _) = std::sync::mpsc::channel();
        app.enable_jobs(PathBuf::from("/dev/null/jobs"), vec!["gh".into(), "pr-review".into()], tx);
        let running = job(&app, "a", "api#512", JobKind::Round, JobState::Running, 60, None);
        let queued = job(&app, "b", "api#477", JobKind::Round, JobState::Queued, 10, None);
        app.jobs.jobs.extend([running, queued]);
        app.turn_reads = gh_pr_review_dash::turn_reads::TurnReads::new(Some(Default::default()));
        let text = text(&render(&mut app, 120, 40));
        let row = |n: &str| text.lines().find(|l| l.contains(&format!(" {n} "))).unwrap().to_string();
        assert!(row("#486").starts_with("|  * NOW  #486 "), "unread: {}", row("#486"));
        assert!(row("#512").starts_with("|  @ WAIT #512 "), "running: {}", row("#512"));
        assert!(row("#477").starts_with("|  . WAIT #477 "), "queued: {}", row("#477"));
    }

    /// Under a held lane (the lane view), a row's mark is indented with it, a column before its stage.
    #[test]
    fn a_held_lane_s_row_marks_before_its_stage() {
        let mut app = app("held");
        let mut status = app.status.clone().unwrap();
        status.prs.iter_mut().find(|p| p.key.ends_with("docs#142")).unwrap().shepherd_pending = 1;
        app.set_status(status);
        press(&mut app, "v");
        let text = text(&render(&mut app, 160, 45));
        let row = text.lines().find(|l| l.contains(" #142 ")).unwrap();
        assert!(row.starts_with("│    ✎ WAIT docs "), "{row}");
    }

    #[test]
    fn jobs_header_and_toast_80x24() {
        let mut app = app("header");
        with_jobs(&mut app);
        app.push_toast(Toast {
            text: "Loop check stopped #790 · churning · see the diagnosis".into(),
            level: Level::Warn,
        });
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// `r`: the dialog once the loop check answered, as `code` and `decision`.
    fn round_dialog(name: &str, keys: &str, code: i32, decision: &str) -> App {
        let mut app = app(name);
        press(&mut app, keys);
        press(&mut app, "r");
        let id = match &app.effects.last() {
            Some(gh_pr_review_dash::app::Effect::Check(req)) => req.id,
            other => panic!("{other:?}"),
        };
        let decision: LoopDecision = serde_json::from_str(decision).unwrap();
        let answer = CheckAnswer { code, decision, login: "ana".into(), host: "github.com".into() };
        app.on_worker(WorkerMsg::Check { id, result: Box::new(Ok(answer)) });
        app
    }

    #[test]
    fn round_dialog_run_160x45() {
        let mut app = round_dialog(
            "run",
            "]",
            0,
            r#"{"next_round":3,"label":"early","series":[9,7],"decision":"run","reason":null,"suggestion":null}"#,
        );
        insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
    }

    /// GitHub can't merge the PR (8): the notice, exactly as it would be posted, and the two commands.
    #[test]
    fn round_dialog_not_mergeable_120x45() {
        let mut app = round_dialog(
            "not-mergeable",
            "]",
            8,
            &format!(
                r#"{{"next_round":3,"label":"early","series":[9,7],"decision":"run","reason":null,"suggestion":null,
                "merge":{{"verdict":"stop","reason":"conflicts","status":"DIRTY","mergeable":"CONFLICTING",
                "head":"abc1234","base":"main","branch":"export-cursor","author":"dana",
                "notice":"<!-- gh-pr-review:merge-gate head=abc1234 reason=conflicts -->\n@dana This PR has merge conflicts with `main`, so its review is on hold: GitHub can't merge it as it is.\n\nTo continue: merge `main` into `export-cursor` (or rebase it onto `main`), resolve the conflicts and push. Once the PR can be merged, ask for the review again.\n\n---\n*gh pr-review · merge check on `abc1234`: no review was run.*",
                "revision":"{}","told":"no"}}}}"#,
                "0".repeat(64)
            ),
        );
        insta::assert_snapshot!(text(&render(&mut app, 120, 45)));
    }

    /// The dialog advertises the `set_model` key it takes, and only that one: the first single key of the binding
    /// that is not one of the dialog's own (a sequence, `gm`, can't be pressed in it). The dialog's own letters compare
    /// the modifiers: `ctrl+y` bound to `set_model` opens the input, and `y` still starts.
    #[test]
    fn round_dialog_model_key_follows_the_binding() {
        let decision =
            r#"{"next_round":3,"label":"early","series":[9,7],"decision":"run","reason":null,"suggestion":null}"#;
        let ctrl_y = KeyEvent::new(KeyCode::Char('y'), KeyModifiers::CONTROL);
        // set_model's keys, the key the dialog shows and takes (none: no hint), and a key it shows that it takes.
        let cases: [(&[&str], Option<&str>, Option<KeyEvent>); 5] = [
            (&["m"], Some("m"), Some(KeyEvent::new(KeyCode::Char('m'), KeyModifiers::NONE))),
            (&["ctrl+y"], Some("ctrl+y"), Some(ctrl_y)),
            (&["gm"], None, None),
            (&["gm", "M"], Some("M"), Some(KeyEvent::new(KeyCode::Char('M'), KeyModifiers::SHIFT))),
            (&["y"], None, None),
        ];
        for (keys, shown, press_it) in cases {
            let mut app = round_dialog("model-key", "]", 0, decision);
            // Never written: no enter in the input.
            app.config_path = Some(std::env::temp_dir().join("gh-pr-review-dash-render-model-key/config.json"));
            let spec = gh_pr_review_dash::config::KeySpec::Many(keys.iter().map(|k| k.to_string()).collect());
            let overrides = [("set_model".to_string(), spec)].into_iter().collect();
            let (keymap, warnings) = Keymap::with_overrides(&overrides);
            assert!(warnings.is_empty(), "{warnings:?}");
            app.keymap = keymap;
            let screen = text(&render(&mut app, 160, 45));
            match shown {
                Some(k) => {
                    assert!(screen.contains(&format!("  {k} changes it")), "{keys:?}: {screen}");
                    assert!(screen.contains(&format!("  {k} model  ")), "{keys:?}: the footer: {screen}");
                }
                None => {
                    assert!(!screen.contains("changes it"), "{keys:?}: {screen}");
                    assert!(!screen.contains(" model  esc"), "{keys:?}: the footer: {screen}");
                }
            }
            app.dialog_view.seen_all = true;
            if let Some(ev) = press_it {
                app.handle_key(ev);
                assert_eq!(app.mode, gh_pr_review_dash::app::Mode::Model, "{keys:?}");
                assert!(app.dialog.is_some(), "{keys:?}: the dialog stays under the input");
                press(&mut app, "\x1b");
            }
            // `ctrl+y`, unbound or set_model's: never the dialog's `y`.
            app.handle_key(ctrl_y);
            assert!(app.dialog.is_some(), "{keys:?}: ctrl+y started the round");
            if app.mode == gh_pr_review_dash::app::Mode::Model {
                press(&mut app, "\x1b");
            }
            // `gm`: no model input in the dialog.
            if keys == ["gm"] {
                press(&mut app, "gm");
                assert_eq!(app.mode, gh_pr_review_dash::app::Mode::Normal);
                assert!(app.dialog.is_some());
            }
            // `y` starts, whichever key set_model has.
            press(&mut app, "y");
            assert!(app.dialog.is_none(), "{keys:?}: y did not start");
        }
    }

    /// `m` in the `r` dialog: the input over it, then the dialog with the new model and its command.
    #[test]
    fn round_dialog_model_120x40() {
        let mut app = round_dialog(
            "model",
            "]",
            0,
            r#"{"next_round":3,"label":"early","series":[9,7],"decision":"run","reason":null,"suggestion":null}"#,
        );
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-render-model-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        app.config_path = Some(dir.join("config.json"));
        press(&mut app, "m");
        press(&mut app, "github-copilot/claude-sonnet-5");
        insta::assert_snapshot!("round_dialog_model_input_120x40", text(&render(&mut app, 120, 40)));
        press(&mut app, "\n");
        let Some(gh_pr_review_dash::app::Effect::SaveModel(req)) = app.effects.pop() else {
            panic!("{:?}", app.effects)
        };
        let result = gh_pr_review_dash::run_model::save_work(&req);
        app.on_worker(WorkerMsg::Model { id: req.id, model: req.model.clone(), result });
        insta::assert_snapshot!("round_dialog_model_saved_120x40", text(&render(&mut app, 120, 40)));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn round_dialog_stop_120x40() {
        let mut app = round_dialog(
            "stop",
            ON_813,
            3,
            r#"{"next_round":15,"label":"churning","flags":["approach-stuck"],"series":[9,12,8,11,9,10,10,11,12,8,10,10,9,12],
              "decision":"stop","reason":"Churning in rounds 12 and 14: blocking findings do not go down",
              "suggestion":"Settle the approach before the next round: answer the approach questions"}"#,
        );
        insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
    }

    #[test]
    fn round_dialog_nothing_new_80x24() {
        let mut app = round_dialog(
            "nothing-new",
            "jj",
            5,
            r#"{"next_round":3,"label":"early","series":[5,3],"decision":"nothing-new","reason":"no new commits since round 2"}"#,
        );
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// A loop check that failed: the dialog shows the error, and only closes.
    #[test]
    fn round_dialog_check_failed_80x24() {
        let mut app = app("failed");
        press(&mut app, "r");
        let id = match &app.effects.last() {
            Some(gh_pr_review_dash::app::Effect::Check(req)) => req.id,
            other => panic!("{other:?}"),
        };
        app.on_worker(WorkerMsg::Check {
            id,
            result: Box::new(Err("loop check: exited with code 1: Error: no token".into())),
        });
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("Error: no token") && out.contains(" Close "), "{out}");
    }

    /// Long log lines wrap: the log scrolls by screen rows, `G` goes to the end, `F` follows it.
    #[test]
    fn log_view_wraps_long_lines_80x24() {
        let mut app = app("log-wrap");
        with_jobs(&mut app);
        press(&mut app, "J");
        app.view = View::Log;
        let mut lines: Vec<String> = (1..=6).map(|i| format!("    line {i}")).collect();
        lines.push(format!("A paragraph of the review, as the preview prints it: {}", "the words go on ".repeat(12)));
        lines.push("the end".into());
        app.log = Some(LogView { id: "a".into(), lines, size: 1, follow: false, ..LogView::default() });
        let out = text(&render(&mut app, 80, 24));
        insta::assert_snapshot!(out);
        assert!(out.contains("the words go on the words go on"), "{out}");
        let log = app.log.as_ref().unwrap();
        assert_eq!((log.rows, log.view_height), (11, 15));
        // Short enough to show whole: no scroll. Narrower, it scrolls by rows: G to the last one.
        render(&mut app, 40, 12);
        let log = app.log.as_ref().unwrap();
        assert!(log.rows > log.view_height + 8, "{log:?}");
        press(&mut app, "G");
        let out = text(&render(&mut app, 40, 12));
        assert_eq!(app.log.as_ref().unwrap().scroll, app.log.as_ref().unwrap().max_scroll());
        assert!(out.contains("the end"), "{out}");
        press(&mut app, "ggF");
        let out = text(&render(&mut app, 40, 12));
        assert!(app.log.as_ref().unwrap().follow && out.contains("the end"), "{out}");
    }

    /// A long diagnosis in a short terminal: the buttons stay on screen, the text above them scrolls, and the round
    /// starts only once all of the text (the command included) has been on screen.
    #[test]
    fn round_dialog_long_diagnosis_80x24() {
        let reason = "Churning in rounds 12 and 14: blocking findings do not go down. ".repeat(6);
        let suggestion = "Settle the approach before the next round: answer the approach questions. ".repeat(6);
        let decision = format!(
            r#"{{"next_round":15,"label":"churning","series":[9,12,8,11],"decision":"warn","reason":"{}","suggestion":"{}"}}"#,
            reason.trim(),
            suggestion.trim()
        );
        let mut app = round_dialog("long", ON_813, 0, &decision);
        let out = text(&render(&mut app, 80, 24));
        insta::assert_snapshot!(out);
        assert!(out.contains(" Start ") && out.contains("more below"), "{out}");
        assert!(!out.contains("$ gh pr-review"), "the command shows at once: no need to scroll");
        press(&mut app, "\n");
        assert!(app.dialog.is_some(), "it started with the command off screen");
        assert_eq!(app.message.as_ref().unwrap().text, "Read the whole dialog first: j or ↓ scrolls it");
        // Scrolled to the end (each step drawn): the command shows, and Start starts.
        for _ in 0..30 {
            press(&mut app, "j");
            render(&mut app, 80, 24);
        }
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("$ gh pr-review") && out.contains(" Start ") && !out.contains("more below"), "{out}");
        press(&mut app, "\n");
        assert!(app.dialog.is_none());
        assert_eq!(app.message.as_ref().unwrap().text, "Starting the round of #813…");
        // A dialog that fits is seen once drawn: Start at once.
        let mut app = round_dialog("long-fits", ON_813, 0, &decision);
        render(&mut app, 160, 45);
        press(&mut app, "\n");
        assert!(app.dialog.is_none());
        // Never drawn (the answer and the key in one batch of events): not seen.
        let mut app = round_dialog("long-undrawn", ON_813, 0, &decision);
        press(&mut app, "\n");
        assert!(app.dialog.is_some());
    }

    /// The round dialog counts the rows drawn, as the approval's: `G` (or `End`) jumps to the end, drawn, but the rows
    /// between were never on screen: no Start. Every row drawn, page by page: Start. A new size starts the count again.
    #[test]
    fn round_dialog_end_key_is_not_reading_80x24() {
        let reason = "Churning in rounds 12 and 14: blocking findings do not go down. ".repeat(16);
        let suggestion = "Settle the approach before the next round: answer the approach questions. ".repeat(16);
        let decision = format!(
            r#"{{"next_round":15,"label":"churning","series":[9,12,8,11],"decision":"warn","reason":"{}","suggestion":"{}"}}"#,
            reason.trim(),
            suggestion.trim()
        );
        let mut app = round_dialog("end-key", ON_813, 0, &decision);
        render(&mut app, 80, 24);
        for jump in [KeyCode::Char('G'), KeyCode::End] {
            app.dialog_view.scroll = 0;
            render(&mut app, 80, 24);
            app.handle_key(KeyEvent::new(jump, KeyModifiers::NONE));
            let out = text(&render(&mut app, 80, 24));
            assert!(out.contains("$ gh pr-review") && !out.contains("more below"), "{jump:?}: the end, drawn: {out}");
            press(&mut app, "\n");
            assert!(app.dialog.is_some(), "{jump:?}: started with the middle never on screen");
            assert!(!app.dialog_view.seen_all);
        }
        // Back to the top, then page by page, each page drawn.
        app.dialog_view.scroll = 0;
        render(&mut app, 80, 24);
        for _ in 0..20 {
            press(&mut app, " ");
            render(&mut app, 80, 24);
        }
        assert!(app.dialog_view.seen_all, "every row drawn");
        assert!(app.dialog_view.rows > 2 * app.dialog_view.height, "{:?}", app.dialog_view);
        // Another size: counted again.
        render(&mut app, 80, 20);
        assert!(!app.dialog_view.seen_all, "a new size: the rows are counted again");
        app.dialog_view.scroll = 0;
        for _ in 0..30 {
            render(&mut app, 80, 20);
            press(&mut app, "j");
        }
        render(&mut app, 80, 20);
        press(&mut app, "\n");
        assert!(app.dialog.is_none(), "every row drawn: it starts");
    }

    /// Every jobs screen at every size, without a panic.
    #[test]
    fn never_panics_with_jobs() {
        let sizes = [(1, 1), (20, 6), (40, 10), (60, 12), (99, 23), (100, 24), (160, 45)];
        for (w, h) in sizes {
            for keys in ["J", "Jjjj\n", "q", "Jjj\nK"] {
                let mut app = app("panics");
                with_jobs(&mut app);
                app.push_toast(Toast { text: "x".repeat(200), level: Level::Bad });
                press(&mut app, keys);
                if app.view == View::Log {
                    app.log.as_mut().unwrap().lines = vec!["y".repeat(300); 50];
                }
                render(&mut app, w, h);
            }
            let mut app = round_dialog("panics-dialog", ON_813, 3, r#"{"reason":"r","suggestion":"s"}"#);
            render(&mut app, w, h);
        }
    }
}

// ── a PR's actions ─────────────────────────────────────────────────────────

mod actions {
    use super::*;
    use gh_pr_review_dash::model::Status;

    /// `x`: the confirm, with the key it adds and the file it edits.
    #[test]
    fn mute_confirm_80x24() {
        let mut app = app(&DARK);
        app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
        press(&mut app, &format!("{ON_813}x"));
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// `w` on a PR whose worktree is gone (the fixtures' paths are not on this machine), and `a` on one without any.
    #[test]
    fn no_worktree_120x40() {
        let mut app = app(&DARK);
        press(&mut app, &format!("{ON_813}w"));
        insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
        let mut app = super::app(&DARK);
        // infra#57, the third group's: never reviewed here.
        press(&mut app, "]]a");
        let out = text(&render(&mut app, 120, 40));
        assert!(
            out.contains("Can't ask an agent for platform/infra#57")
                && out.contains("No round or preview of it ran here."),
            "{out}"
        );
    }

    /// `a` and `w` ask first: the review worktree is the tool's, the next round or preview resets it.
    #[test]
    fn session_warning_80x24() {
        let mut app = app(&DARK);
        press(&mut app, ON_813);
        app.dialog = Some(gh_pr_review_dash::jobs_app::Dialog::Session {
            key: "github.com/acme/widgets#813".into(),
            need: gh_pr_review_dash::actions_app::NeedsWorktree::Shell,
            path: "/home/mira/repos/widgets.reviews/github.com/acme/widgets/export/813".into(),
            selected: 0,
        });
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// `:unmute` in the palette, then the ignore list it opens.
    #[test]
    fn unmute_palette_and_list_120x40() {
        let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-render-unmute-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let config = dir.join("config.json");
        std::fs::write(&config, r#"{"ignore": ["acme/legacy", "github.com/acme/widgets#801", "bots-org/*"]}"#).unwrap();
        let mut app = app(&DARK);
        app.config_path = Some(config);
        press(&mut app, ":unmute");
        insta::assert_snapshot!("unmute_palette_120x40", text(&render(&mut app, 120, 40)));
        press(&mut app, "\n");
        // The worker reads the list.
        let Some(gh_pr_review_dash::app::Effect::Ignore(req)) = app.effects.pop() else { panic!("{:?}", app.effects) };
        let result = gh_pr_review_dash::actions_app::ignore_work(&req);
        app.on_worker(gh_pr_review_dash::app::WorkerMsg::Ignore { id: req.id, op: req.op, result });
        press(&mut app, "j");
        insta::assert_snapshot!("unmute_list_120x40", text(&render(&mut app, 120, 40)));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `:mute-stale` in the palette, its worker's answer fed: the status of `fixtures/stale` (from the cache, or read
    /// from GitHub when `cached` is false).
    fn mute_stale_app(status: &str, cached: bool) -> App {
        mute_stale_app_with(status, cached, |_| {})
    }

    /// The same, with the status changed by `change` first.
    fn mute_stale_app_with(status: &str, cached: bool, change: impl FnOnce(&mut Status)) -> App {
        use gh_pr_review_dash::app::{Effect, WorkerMsg};
        use gh_pr_review_dash::mute_stale::StaleAnswer;
        let mut app = app(&DARK);
        app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
        press(&mut app, ":mute-stale\n");
        let Some(Effect::Stale(id)) = app.effects.pop() else { panic!("{:?}", app.effects) };
        let text = std::fs::read_to_string(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(status)).unwrap();
        let result = gh_pr_review_dash::model::parse_status(&text).map(|mut s| {
            change(&mut s);
            s
        });
        let result = result.map_err(|e| e.to_string());
        app.on_worker(WorkerMsg::Stale { id, answer: StaleAnswer::Read { cached, result } });
        app
    }

    const STALE: &str = "tests/fixtures/stale/status.json";

    /// `:mute-stale`: your stale PRs checked, the stale review requests not; at 80×24 the list scrolls with the
    /// cursor, a group's header with its first row.
    #[test]
    fn mute_stale_80x24() {
        let mut app = mute_stale_app(STALE, true);
        insta::assert_snapshot!("mute_stale_80x24_top", text(&render(&mut app, 80, 24)));
        // The last row, checked: the review requests in view.
        press(&mut app, "G ");
        insta::assert_snapshot!("mute_stale_80x24_end", text(&render(&mut app, 80, 24)));
        // Back up to the first of the requests: its header shows; to the top, the first group's.
        press(&mut app, "kk");
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("Stale review requests · 1 of 3 checked"), "{out}");
        press(&mut app, "g");
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("Your stale PRs · 14 of 14 checked") && out.contains("↓ more"), "{out}");
    }

    /// The whole list at 120×40, with a group unchecked (`a`), read from GitHub (no status cache).
    #[test]
    fn mute_stale_120x40() {
        let mut app = mute_stale_app(STALE, false);
        press(&mut app, "ja");
        insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
    }

    /// No stale PR to mute (the fixtures' one is ignored already).
    #[test]
    fn mute_stale_empty_80x24() {
        let mut app = mute_stale_app("tests/fixtures/status.json", true);
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
        press(&mut app, "\n");
        assert_eq!(app.mode, gh_pr_review_dash::app::Mode::Normal);
    }

    /// A read with an account that failed (`ok: false`, as `status` exits 1 with the others' PRs): the PRs read are
    /// listed, and one line names the account not read and its error; empty, the list does not say there are none.
    #[test]
    fn mute_stale_incomplete_80x24() {
        let incomplete = "✗ Incomplete: could not read mira@git.example.com (token expired;";
        // Partial: the stale fixture's git.example.com account failed; the PRs of the others are listed.
        let mut app = mute_stale_app(STALE, true);
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains(incomplete), "{out}");
        assert!(out.contains("Your stale PRs · 14 of 14 checked"), "{out}");
        // Two failed, one without its error: both in the same line.
        let mut app = mute_stale_app_with(STALE, true, |s| s.accounts[1].ok = false);
        let out = text(&render(&mut app, 120, 40));
        assert!(
            out.contains("✗ Incomplete: could not read mira-work@github.com, mira@git.example.com (token"),
            "{out}"
        );
        // Empty, with an account that failed (the fixtures' mira@git.example.com): not "No stale PRs to mute.".
        let mut app = mute_stale_app("tests/fixtures/status.json", true);
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("No stale PRs found, but the list is incomplete:"), "{out}");
        assert!(out.contains(incomplete) && !out.contains("No stale PRs to mute."), "{out}");
        // Control: every account read, the list as it was, empty or not.
        let all_ok = |s: &mut Status| s.accounts.iter_mut().for_each(|a| a.ok = true);
        let mut app = mute_stale_app_with(STALE, true, all_ok);
        let out = text(&render(&mut app, 80, 24));
        assert!(!out.contains("Incomplete") && out.contains("Your stale PRs · 14 of 14 checked"), "{out}");
        let mut app = mute_stale_app_with("tests/fixtures/status.json", true, all_ok);
        let out = text(&render(&mut app, 80, 24));
        assert!(!out.contains("Incomplete") && out.contains("No stale PRs to mute."), "{out}");
    }

    /// Your stale PRs only, more than fit at 80×24: at the last row (`G`), the empty group of review requests below it
    /// is shown, and no "↓ more" is left with nothing more to reach. The same at the top with review requests only
    /// (`G`, then `g`): the empty group above, no "↑ more".
    #[test]
    fn mute_stale_one_group_80x24() {
        let all_ok = |s: &mut Status| s.accounts.iter_mut().for_each(|a| a.ok = true);
        let mut app = mute_stale_app_with(STALE, true, |s| {
            all_ok(s);
            s.prs.retain(|p| p.roles.iter().any(|r| r == "author"));
        });
        let out = text(&render(&mut app, 80, 24));
        assert!(out.contains("↓ more"), "control: the list is longer than the screen\n{out}");
        press(&mut app, "G");
        let out = text(&render(&mut app, 80, 24));
        insta::assert_snapshot!("mute_stale_yours_only_80x24_end", out);
        assert!(!out.contains("↓ more") && out.contains("↑ more"), "{out}");
        assert!(out.contains("Stale review requests · 0 of 0 checked") && out.contains("None."), "{out}");
        let mut app = mute_stale_app_with(STALE, true, |s| {
            all_ok(s);
            for p in &mut s.prs {
                p.roles.retain(|r| r != "author");
                p.roles.push("reviewer".into());
            }
        });
        press(&mut app, "G");
        render(&mut app, 80, 24);
        press(&mut app, "g");
        let out = text(&render(&mut app, 80, 24));
        assert!(!out.contains("↑ more") && out.contains("↓ more"), "{out}");
        assert!(out.contains("Your stale PRs · 0 of 0 checked") && out.contains("None."), "{out}");
    }

    /// The checklist, empty or not, and its confirm, at any size.
    #[test]
    fn mute_stale_never_panics_at_any_size() {
        for (w, h) in [(1, 1), (10, 3), (20, 6), (40, 10), (60, 12), (99, 23), (139, 30)] {
            for status in [STALE, "tests/fixtures/status.json"] {
                let mut app = mute_stale_app(status, true);
                render(&mut app, w, h);
                press(&mut app, "G kk a");
                render(&mut app, w, h);
                press(&mut app, "\n");
                render(&mut app, w, h);
            }
        }
    }

    /// enter: the confirm, with the count, what it does and the keys it adds.
    #[test]
    fn mute_stale_confirm_80x24() {
        let mut app = mute_stale_app(STALE, true);
        press(&mut app, "\n");
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// No status cache: the dialog says GitHub is read.
    #[test]
    fn mute_stale_reading_github_80x24() {
        use gh_pr_review_dash::app::{Effect, WorkerMsg};
        use gh_pr_review_dash::mute_stale::StaleAnswer;
        let mut app = app(&DARK);
        app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
        press(&mut app, ":mute-stale\n");
        let Some(Effect::Stale(id)) = app.effects.pop() else { panic!("{:?}", app.effects) };
        let why = "status --json --cached --all: exited with code 1: Error: no status result yet";
        app.on_worker(WorkerMsg::Stale { id, answer: StaleAnswer::NoCache(why.into()) });
        insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
    }

    /// `m`: the input for `dash.model`, empty (the CLI's default), then with a model that is not one.
    #[test]
    fn model_input_80x24() {
        let mut app = app(&DARK);
        app.config_path = Some(PathBuf::from("/home/mira/.config/gh-pr-review/config.json"));
        press(&mut app, "m");
        insta::assert_snapshot!("model_input_80x24", text(&render(&mut app, 80, 24)));
        press(&mut app, "claude sonnet");
        insta::assert_snapshot!("model_input_invalid_120x40", text(&render(&mut app, 120, 40)));
        press(&mut app, "\n");
        assert_eq!(app.mode, gh_pr_review_dash::app::Mode::Model, "not a model: the input stays");
    }

    /// The dashboard's model (dash.model) in the header; the CLI's when its `--default-model` failed: "gh pr-review
    /// default", and the error on the message line. At 80 columns, the header has no room for it. The shepherd's
    /// drafts come next: the model is the first left out when the line is short, then the drafts.
    #[test]
    fn model_in_the_header() {
        let mut app = app(&DARK);
        app.config.model = Some("github-copilot/claude-sonnet-5".into());
        let out = text(&render(&mut app, 160, 45));
        assert!(out.lines().next().unwrap().contains("model github-copilot/claude-sonnet-5 · ✎ 2 drafts · "), "{out}");
        let out = text(&render(&mut app, 120, 40));
        let head = out.lines().next().unwrap();
        assert!(!head.contains("model") && head.contains(" ✎ 2 drafts · 3 accounts"), "{out}");
        let out = text(&render(&mut app, 80, 24));
        let head = out.lines().next().unwrap();
        assert!(!head.contains("model") && !head.contains("drafts"), "{out}");
        app.set_inbox(
            gh_pr_review_dash::model::parse_inbox(r#"{"schema":1,"proposals":[]}"#).map_err(|e| e.to_string()),
        );
        let out = text(&render(&mut app, 120, 40));
        assert!(out.lines().next().unwrap().contains("model github-copilot/claude-sonnet-5 · "), "no drafts: {out}");
        let mut app = super::app(&DARK);
        app.cli_model = None;
        app.default_model_read(Err("--default-model: Unknown option: --default-model  (try --help)".into()));
        insta::assert_snapshot!("model_unknown_120x40", text(&render(&mut app, 120, 40)));
    }

    /// The Findings tab with the detail focused: the cursor on a finding, and `e` in the footer.
    #[test]
    fn findings_cursor_120x40() {
        let mut app = app(&DARK);
        press(&mut app, &format!("{ON_813}3\tjjjjjjjj"));
        insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
    }
}
