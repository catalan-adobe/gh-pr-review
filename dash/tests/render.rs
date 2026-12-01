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
use ratatui::buffer::Buffer;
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
    app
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

/// Selects widgets#813 (14 rounds, Churning, superseded by #823): the last but one row, with the others.
const ON_813: &str = "Gk";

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

#[test]
fn narrow_80x24_detail_full_screen() {
    let mut app = app(&DARK);
    app.size = (80, 24);
    press(&mut app, "j\n");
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

// ── detail tabs and overlays ───────────────────────────────────────────────

#[test]
fn rounds_tab_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}\n2G"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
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
    // cli#88: round 2's record failed, so its counts are unknown (`?`, never 0) and its list is gone.
    press(&mut app, "jjjjjj\n2G");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn unknown_counts_round_review_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "jjjjjj\n2G\n");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn dropped_findings_list_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "jjjjjj\n3");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn threads_tab_160x45() {
    let mut app = app(&DARK);
    press(&mut app, "jj4");
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
}

#[test]
fn shepherd_tab_120x40() {
    let mut app = app(&DARK);
    press(&mut app, "5");
    insta::assert_snapshot!(text(&render(&mut app, 120, 40)));
}

#[test]
fn missing_detail_80x24() {
    let mut app = app(&DARK);
    app.size = (80, 24);
    // infra#57 has no show fixture: the detail shows the error, the rest still works.
    press(&mut app, "jjj\n");
    insta::assert_snapshot!(text(&render(&mut app, 80, 24)));
}

#[test]
fn help_overlay_160x45() {
    let mut app = app(&DARK);
    press(&mut app, &format!("{ON_813}?"));
    insta::assert_snapshot!(text(&render(&mut app, 160, 45)));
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
    let body = |s: &str| s.lines().skip(5).take(34).map(|l| l.chars().skip(80).collect::<String>()).collect::<Vec<_>>();
    assert_eq!(body(&during), body(&before));
    assert!(during.lines().nth(4).unwrap().contains("⟳ updating"), "{during}");
    app.effects.clear();
    app.request_show(std::time::Instant::now(), std::time::Duration::ZERO);
    let Some(Effect::LoadShow(req)) = app.effects.last().cloned() else { panic!("{:?}", app.effects) };
    app.on_worker(WorkerMsg::Show { id: req.id, key: req.key, result: Err("show: timed out after 90s".into()) });
    let after = text(&render(&mut app, 160, 45));
    assert_eq!(app.detail.scroll, scroll);
    assert_eq!(body(&after), body(&before));
    insta::assert_snapshot!(after);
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
    // Every tab, a round's review, threads unfolded, help, palette and filter.
    let paths = ["", "\n1", "\n2", "\n2G\n", "\n3", "\n4\n", "\n5", "?", ":", "/x", "jjjj\n3", "G\n2"];
    for (w, h) in sizes {
        for keys in paths {
            let mut app = app(&DARK);
            app.size = (w, h);
            press(&mut app, keys);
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
