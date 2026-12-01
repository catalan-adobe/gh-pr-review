//! `gh-pr-review-dash`: the terminal dashboard for `gh pr-review`.

use crossterm::event::{self, KeyEventKind};
use gh_pr_review_dash::Event;
use gh_pr_review_dash::app::App;
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::{self, ThemeMode};
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::launcher;
use gh_pr_review_dash::theme::Theme;
use gh_pr_review_dash::ui;
use std::io::Write;
use std::path::PathBuf;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const USAGE: &str = "\
gh-pr-review-dash: a terminal dashboard for gh pr-review

Usage: gh-pr-review-dash [--fixtures <dir>] [--ascii] [--theme auto|dark|light]

Options:
  --fixtures <dir>  Read <dir>/status.json and <dir>/show/*.json instead of running the CLI
                    (also GH_PR_REVIEW_DASH_FIXTURES)
  --ascii           ASCII symbols, sparklines and borders
  --theme <mode>    auto, dark or light (default: dash.theme.mode in the config)
  -h, --help        This help
  -V, --version     The version

Environment:
  GH_PR_REVIEW_BIN  The CLI to run (default: gh pr-review)
  NO_COLOR          No colors
  XDG_CONFIG_HOME   The config is ${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json
  GH_PR_REVIEW_STATE, XDG_STATE_HOME
                    The CLI's state folder: jobs keep their files in its jobs/ folder

Keys: ? in the dashboard lists them all.
";

struct Args {
    fixtures: Option<PathBuf>,
    ascii: bool,
    theme: Option<ThemeMode>,
}

fn parse_args() -> Result<Args, String> {
    let mut args = Args { fixtures: None, ascii: false, theme: None };
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        match a.as_str() {
            "--fixtures" => args.fixtures = Some(it.next().ok_or("--fixtures needs a directory")?.into()),
            s if s.starts_with("--fixtures=") => args.fixtures = Some(s["--fixtures=".len()..].into()),
            "--ascii" => args.ascii = true,
            "--theme" => {
                let v = it.next().ok_or("--theme needs auto, dark or light")?;
                args.theme = Some(ThemeMode::parse(&v).ok_or(format!("--theme: unknown mode {v:?}"))?);
            }
            "-h" | "--help" => {
                print!("{USAGE}");
                std::process::exit(0);
            }
            "-V" | "--version" => {
                println!("gh-pr-review-dash {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            other => return Err(format!("unknown argument {other:?} (see --help)")),
        }
    }
    if args.fixtures.is_none() {
        args.fixtures = std::env::var_os("GH_PR_REVIEW_DASH_FIXTURES").filter(|v| !v.is_empty()).map(PathBuf::from);
    }
    Ok(args)
}

fn unix_now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

fn main() {
    let args = match parse_args() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("gh-pr-review-dash: {e}");
            std::process::exit(2);
        }
    };
    if let Some(dir) = &args.fixtures
        && !dir.join("status.json").is_file()
    {
        eprintln!("gh-pr-review-dash: no status.json in {}", dir.display());
        std::process::exit(2);
    }

    let (cfg, cfg_warning) = config::load(config::config_path().as_deref());
    let no_color = std::env::var_os("NO_COLOR").is_some_and(|v| !v.is_empty());
    let theme = Theme::from_config(&cfg.theme, args.theme, no_color, args.ascii);
    let (keymap, key_warnings) = Keymap::with_overrides(&cfg.keys);
    let source = match &args.fixtures {
        Some(dir) => Source::Fixtures(dir.clone()),
        None => Source::from_bin(std::env::var("GH_PR_REVIEW_BIN").ok().as_deref()),
    };

    let mut app = App::new(cfg, theme, keymap);
    app.now = unix_now();
    if args.fixtures.is_some() {
        app.source_note = Some("fixtures".into());
    }
    if let Some(w) = cfg_warning.or_else(|| key_warnings.first().cloned()) {
        app.warn(w);
    }
    app.start();
    let (tx, rx) = mpsc::channel::<Event>();
    // Jobs run the CLI and keep their files in its state folder: not with fixtures. The jobs worker makes the folder.
    if let Source::Cli(argv) = &source {
        match launcher::state_root() {
            Some(root) => app.enable_jobs(root.join("jobs"), argv.clone(), tx.clone()),
            None => app.warn("No jobs: no state folder (HOME is not set)"),
        }
    }

    let mut terminal = ratatui::init();
    let result = run(&mut terminal, &mut app, &source, tx, rx);
    ratatui::restore();
    // The stops under way finish (SIGTERM, then SIGKILL; at most 5 s): a quit does not leave a job half stopped. The
    // jobs left running go on.
    let stopping = app.stopping();
    if stopping > 0 {
        eprintln!("gh-pr-review-dash: stopping {stopping} job{}…", if stopping == 1 { "" } else { "s" });
    }
    if !app.shutdown_jobs() {
        eprintln!("gh-pr-review-dash: the jobs worker did not answer: a stop may not have finished");
    }
    // The CLI calls still running, with every process they started, end with the dashboard.
    cli::stop_all();
    if let Err(e) = result {
        eprintln!("gh-pr-review-dash: {e}");
        std::process::exit(1);
    }
}

fn run(
    terminal: &mut ratatui::DefaultTerminal,
    app: &mut App,
    source: &Source,
    tx: mpsc::Sender<Event>,
    rx: mpsc::Receiver<Event>,
) -> std::io::Result<()> {
    // Terminal events.
    let input_tx = tx.clone();
    thread::spawn(move || {
        while let Ok(ev) = event::read() {
            if input_tx.send(Event::Term(ev)).is_err() {
                break;
            }
        }
    });
    // The tick: clock, periodic refresh, debounced detail loads.
    let tick_tx = tx.clone();
    thread::spawn(move || {
        loop {
            thread::sleep(Duration::from_millis(200));
            if tick_tx.send(Event::Tick).is_err() {
                break;
            }
        }
    });

    loop {
        for effect in app.effects.drain(..) {
            cli::spawn(source, effect, tx.clone());
        }
        terminal.draw(|f| ui::draw(f, app))?;
        // dash.notify: a bell or a desktop notification (OSC 9) for a job's end.
        if !app.alerts.is_empty() {
            let mut out = std::io::stdout();
            for alert in app.alerts.drain(..) {
                out.write_all(alert.as_bytes())?;
            }
            out.flush()?;
        }

        let Ok(first) = rx.recv() else { break };
        let mut pending = vec![first];
        // Handle everything already queued before drawing again.
        while let Ok(ev) = rx.try_recv() {
            pending.push(ev);
        }
        for ev in pending {
            match ev {
                Event::Term(event::Event::Key(k)) if k.kind != KeyEventKind::Release => app.handle_key(k),
                Event::Term(event::Event::Resize(w, h)) => app.size = (w, h),
                Event::Term(_) => {}
                Event::Tick => {
                    app.now = unix_now();
                    app.tick(Instant::now());
                }
                Event::Worker(msg) => app.on_worker(msg),
            }
        }
        if app.should_quit {
            break;
        }
    }
    Ok(())
}
