//! The whole sequence through the worker threads, with a stub CLI that answers late: the cached list, the fresh list,
//! the selected PR's detail as the account that listed it, a refresh. The detail stays on screen once read, one `show`
//! runs at a time, and the last answer is the fresh one.
#![cfg(unix)]

use gh_pr_review_dash::Event;
use gh_pr_review_dash::app::{App, Freshness, ShowState};
use gh_pr_review_dash::cli::{self, Source};
use gh_pr_review_dash::config::Config;
use gh_pr_review_dash::keys::Keymap;
use gh_pr_review_dash::theme::{Mode, Theme};
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant};

const STATUS: &str = r#"{"schema":1,"accounts":[{"host":"github.com","user":"me","ok":true},
{"host":"github.com","user":"alt","ok":true}],"prs":[
{"key":"github.com/o/r#1","url":"https://github.com/o/r/pull/1","account":"alt","turn":{"who":"me"},"label":"new"},
{"key":"github.com/o/r#2","url":"https://github.com/o/r/pull/2","account":"me","turn":{"who":"author"},"label":"new"}]}"#;

/// A CLI that prints STATUS (after 300 ms without --cached) and, after 200 ms, a `show` whose description counts the
/// show calls. Each show call is logged; one that starts while another runs is logged as an overlap.
const CLI: &str = r#"d=$(dirname "$0")
case "$*" in
"status --json --cached") cat "$d/status.json" ;;
"status --json") sleep 0.3; cat "$d/status.json" ;;
show*)
	mkdir "$d/running" 2>/dev/null || echo overlap >>"$d/overlaps"
	echo "$*" >>"$d/calls"
	sleep 0.2
	n=$(wc -l <"$d/calls" | tr -d ' ')
	rmdir "$d/running"
	printf '{"schema":1,"key":"%s","description":"call %s","rounds":[]}\n' "${2#https://}" "$n" ;;
*) echo "unexpected: $*" >&2; exit 9 ;;
esac
"#;

fn description(app: &App) -> Option<(String, Freshness)> {
    match app.selected_show()? {
        ShowState::Loaded(s, f) => Some((s.description.clone().unwrap_or_default(), f)),
        _ => None,
    }
}

/// Runs the app's effects in worker threads and feeds it their answers and ticks until `done`, for at most 10 s.
fn pump(
    app: &mut App,
    source: &Source,
    rx: &mpsc::Receiver<Event>,
    tx: &mpsc::Sender<Event>,
    done: impl Fn(&App) -> bool,
    mut each: impl FnMut(&App),
) {
    let until = Instant::now() + Duration::from_secs(10);
    while !done(app) {
        assert!(Instant::now() < until, "not done in 10 s");
        for effect in app.effects.drain(..) {
            cli::spawn(source, effect, tx.clone());
        }
        if let Ok(Event::Worker(msg)) = rx.recv_timeout(Duration::from_millis(20)) {
            app.on_worker(msg);
        }
        app.tick(Instant::now());
        each(app);
    }
}

#[test]
fn status_select_show_refresh_with_a_slow_cli() {
    let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-sequence-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("status.json"), STATUS).unwrap();
    let script: PathBuf = dir.join("gh-pr-review");
    std::fs::write(&script, CLI).unwrap();
    let source = Source::Cli(vec!["sh".into(), script.display().to_string()]);
    let mut app = App::new(Config::default(), Theme::new(Mode::Dark, "cyan", true, false), Keymap::default());
    let (tx, rx) = mpsc::channel();
    app.start();

    // The cached list, a show on it, the fresh list while that show runs: the detail on screen, then the fresh one.
    pump(
        &mut app,
        &source,
        &rx,
        &tx,
        |a| !a.refreshing && matches!(description(a), Some((_, Freshness::Fresh))),
        |_| {},
    );
    assert_eq!(app.selected.as_deref(), Some("github.com/o/r#1"));
    let calls = || std::fs::read_to_string(dir.join("calls")).unwrap();
    // PR 1 is alt's: its detail is read as alt, on its URL.
    assert!(calls().lines().all(|l| l == "show https://github.com/o/r/pull/1 --json -u alt"), "{}", calls());
    let first = description(&app).unwrap().0;

    // A refresh: the detail stays on screen until the fresh one replaces it.
    app.refresh();
    let mut seen_updating = false;
    pump(
        &mut app,
        &source,
        &rx,
        &tx,
        |a| !a.refreshing && matches!(description(a), Some((d, Freshness::Fresh)) if d != first),
        |a| {
            let d = description(a).expect("the detail stays on screen");
            seen_updating |= d.1 == Freshness::Updating;
        },
    );
    assert!(seen_updating);
    let n = calls().lines().count();
    assert_eq!(description(&app).unwrap().0, format!("call {n}"));
    assert!(!dir.join("overlaps").exists(), "two shows ran at once");
    let _ = std::fs::remove_dir_all(&dir);
}
