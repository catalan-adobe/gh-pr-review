//! `gh-pr-review-dash`: the terminal dashboard for `gh pr-review`.

use crossterm::event::{self, KeyEventKind};
use gh_pr_review_dash::Event;
use gh_pr_review_dash::actions_app::Tools;
use gh_pr_review_dash::app::App;
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::{self, ThemeMode};
use gh_pr_review_dash::handover::{self, InputGate, Screen};
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::launcher;
use gh_pr_review_dash::mouse_app;
use gh_pr_review_dash::theme::Theme;
use gh_pr_review_dash::turn_reads::{self, Changes, TurnReads};
use gh_pr_review_dash::ui;
use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, mpsc};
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
                    The CLI's state folder: job files, agent briefs and the dashboard's read turns
  SHELL, EDITOR, PAGER
                    w, e and d run them (default: /bin/sh, vi, less -R)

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
    // `config-edit`: the config's holds and lanes, for gh pr-review hold, unhold and lane (gh_pr_review_dash::organize).
    let argv: Vec<String> = std::env::args().skip(1).collect();
    if argv.first().is_some_and(|a| a == "config-edit") {
        std::process::exit(gh_pr_review_dash::organize::run(&argv[1..]));
    }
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

    let config_path = config::config_path();
    let (cfg, cfg_warning) = config::load(config_path.as_deref());
    let no_color = std::env::var_os("NO_COLOR").is_some_and(|v| !v.is_empty());
    let theme = Theme::from_config(&cfg.theme, args.theme, no_color, args.ascii);
    let (keymap, key_warnings) = Keymap::with_overrides(&cfg.keys);
    let source = match &args.fixtures {
        Some(dir) => Source::Fixtures(dir.clone()),
        None => Source::from_bin(std::env::var("GH_PR_REVIEW_BIN").ok().as_deref()),
    };

    let mut app = App::new(cfg, theme, keymap);
    app.now = unix_now();
    app.tools = Tools::from_env();
    if let Source::Cli(argv) = &source {
        app.cli = Some(argv.clone());
    }
    app.state_root = launcher::state_root();
    app.config_path = config_path;
    let (tx, rx) = mpsc::channel::<Event>();
    let mut turn_writer = None;
    let mut turn_thread = None;
    app.fixtures = args.fixtures.is_some();
    if app.fixtures {
        app.source_note = Some("fixtures".into());
    } else if let Some(root) = &app.state_root {
        let path = root.join("dash-turns-seen.json");
        match turn_reads::load(&path) {
            Ok(seen) => {
                app.turn_reads = TurnReads::new(seen);
                let (writer, changes) = mpsc::channel::<Changes>();
                let events = tx.clone();
                turn_thread = Some(thread::spawn(move || {
                    for change in changes {
                        if let Err(e) = turn_reads::save(&path, change) {
                            let _ = events.send(Event::Worker(gh_pr_review_dash::app::WorkerMsg::TurnReadsError(e)));
                        }
                    }
                }));
                turn_writer = Some(writer);
            }
            Err(e) => app.warn(format!("Could not load read turns: {e}")),
        }
    }
    if let Some(w) = cfg_warning.or_else(|| key_warnings.first().cloned()) {
        app.warn(w);
    }
    app.start();
    // Jobs run the CLI and keep their files in its state folder: not with fixtures. The jobs worker makes the folder.
    if let Source::Cli(argv) = &source {
        match launcher::state_root() {
            Some(root) => app.enable_jobs(root.join("jobs"), argv.clone(), tx.clone()),
            None => app.warn("No jobs: no state folder (HOME is not set)"),
        }
    }

    let mut terminal = ratatui::init();
    // A panic leaves the mouse to the terminal too (ratatui's hook leaves raw mode and the alternate screen).
    let restore = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        mouse_capture(false);
        restore(info);
    }));
    let result = run(&mut terminal, &mut app, &source, tx, rx, turn_writer.as_ref());
    mouse_capture(false);
    ratatui::restore();
    // Flush acknowledgments queued just before quit. The terminal is already restored.
    drop(turn_writer);
    if let Some(t) = turn_thread {
        let _ = t.join();
    }
    // What the shepherd command the quit waited for answered (its URLs, or why it posted nothing).
    if let Some(note) = &app.exit_note {
        eprintln!("gh-pr-review-dash: {note}");
    }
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

/// Turns the terminal's mouse reports on (the lane view) or off. Off is written however it was: it costs nothing.
fn mouse_capture(on: bool) {
    let mut out = std::io::stdout();
    let seq = if on { mouse_app::CAPTURE_ON } else { mouse_app::CAPTURE_OFF };
    let _ = out.write_all(seq.as_bytes()).and_then(|()| out.flush());
}

/// The terminal, as the handover leaves it and takes it back (`handover.rs`): the input thread paused (else no
/// handover), raw mode and the alternate screen off, the cursor shown, the cooked modes saved; then the cooked modes set
/// again (a program that died may have left any: echo off, no line editing), and only then raw mode (crossterm keeps
/// the modes it finds for the quit), the alternate screen, the next frame drawn whole.
struct Tty<'a> {
    terminal: &'a mut ratatui::DefaultTerminal,
    input: &'a InputGate,
    cooked: Option<(gh_pr_review_dash::sys::Terminal, gh_pr_review_dash::sys::Termios)>,
    /// The mouse captured (the lane view): off for the program, on again after it.
    mouse: bool,
}

impl Screen for Tty<'_> {
    fn leave(&mut self) -> std::io::Result<()> {
        handover::pause_input(self.input, Duration::from_secs(1))?;
        mouse_capture(false);
        if let Err(e) = ratatui::try_restore() {
            self.input.resume();
            return Err(e);
        }
        // Raw mode is off: the modes the dashboard was started with.
        self.cooked = gh_pr_review_dash::sys::Terminal::foreground().and_then(|t| t.modes().map(|m| (t, m)));
        crossterm::execute!(std::io::stdout(), crossterm::cursor::Show)
    }

    fn enter(&mut self) -> std::io::Result<()> {
        use crossterm::terminal::{Clear, ClearType, EnterAlternateScreen};
        // The terminal is the dashboard's again (hand_over took it back): its cooked modes, then raw mode.
        if let Some((t, modes)) = self.cooked.take() {
            t.set_modes(&modes);
        }
        crossterm::terminal::enable_raw_mode()?;
        crossterm::execute!(std::io::stdout(), EnterAlternateScreen, Clear(ClearType::All))?;
        // Both buffers empty: the next frame is drawn whole. (Not `Terminal::clear`, which asks the terminal where its
        // cursor is, and waits for the answer.)
        self.terminal.swap_buffers();
        self.terminal.swap_buffers();
        self.terminal.hide_cursor()?;
        mouse_capture(self.mouse);
        self.input.resume();
        Ok(())
    }
}

fn run(
    terminal: &mut ratatui::DefaultTerminal,
    app: &mut App,
    source: &Source,
    tx: mpsc::Sender<Event>,
    rx: mpsc::Receiver<Event>,
    turn_writer: Option<&mpsc::Sender<Changes>>,
) -> std::io::Result<()> {
    // Terminal events. The thread polls, so that it can stop at the gate while a program has the terminal: a key typed
    // then is the program's.
    let input = Arc::new(InputGate::default());
    let input_tx = tx.clone();
    let gate = input.clone();
    thread::spawn(move || {
        loop {
            gate.wait_open();
            match event::poll(Duration::from_millis(50)) {
                Ok(false) => continue,
                Ok(true) => {}
                Err(_) => break,
            }
            let Ok(ev) = event::read() else { break };
            if input_tx.send(Event::Term(ev)).is_err() {
                break;
            }
        }
        gate.exited();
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

    // The mouse: captured in the lane view only, so that the terminal selects text in the other.
    let mut captured = false;
    loop {
        for effect in app.effects.drain(..) {
            cli::spawn(source, effect, tx.clone());
        }
        if app.mouse_capture() != captured {
            captured = !captured;
            mouse_capture(captured);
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
        // One tick per batch: after a handover, the ticks of the whole time it took are queued.
        let mut ticked = false;
        for ev in pending {
            match ev {
                Event::Term(event::Event::Key(k)) if k.kind != KeyEventKind::Release => app.handle_key(k),
                Event::Term(event::Event::Resize(w, h)) => app.size = (w, h),
                Event::Term(event::Event::Mouse(m)) => app.handle_mouse(m),
                Event::Term(_) => {}
                Event::Tick if ticked => {}
                Event::Tick => {
                    ticked = true;
                    app.now = unix_now();
                    app.tick(Instant::now());
                }
                Event::Worker(msg) => app.on_worker(msg),
            }
        }
        if let Some(change) = app.turn_reads.take_changes()
            && let Some(writer) = turn_writer
        {
            let _ = writer.send(change);
        }
        // Not while the model is being saved, nor while a shepherd approve or reject is asked for or runs, nor while
        // :mute-stale's PRs are being added to the ignore list, nor while a hold is being written: the loop goes on (its
        // effect dispatched) until the worker answers.
        if app.quitting() {
            break;
        }
        // `a`, `w`, `d`, `e`: the program has the terminal until it ends; the workers go on, nothing draws.
        if let Some(h) = app.handover.take() {
            let outcome =
                handover::hand_over(&mut Tty { terminal, input: &input, cooked: None, mouse: captured }, &h.program)?;
            app.handover_done(&h, &outcome);
        }
    }
    Ok(())
}
