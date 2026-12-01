//! Runs `gh pr-review` (or reads fixtures) in worker threads.
//!
//! `GH_PR_REVIEW_BIN` names the CLI: a path to the script, or a command line such as the
//! default `gh pr-review`. With `--fixtures <dir>` the dashboard reads `<dir>/status.json` and
//! `<dir>/show/<key>.json` instead, for development and demos.

use crate::app::{Effect, WorkerMsg};
use crate::model::{DataError, Show, Status, parse_show, parse_status};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc::Sender;
use std::thread;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Source {
    /// The program and its leading arguments, e.g. `["gh", "pr-review"]`.
    Cli(Vec<String>),
    Fixtures(PathBuf),
}

impl Source {
    /// Parses `GH_PR_REVIEW_BIN`: an existing file is one program (its path may hold spaces),
    /// anything else is split on whitespace. Empty or unset gives `gh pr-review`.
    pub fn from_bin(bin: Option<&str>) -> Source {
        match bin.map(str::trim) {
            Some(b) if !b.is_empty() => {
                if Path::new(b).is_file() {
                    Source::Cli(vec![b.to_string()])
                } else {
                    Source::Cli(b.split_whitespace().map(str::to_string).collect())
                }
            }
            _ => Source::Cli(vec!["gh".into(), "pr-review".into()]),
        }
    }

    pub fn describe(&self) -> String {
        match self {
            Source::Cli(argv) => argv.join(" "),
            Source::Fixtures(dir) => format!("fixtures {}", dir.display()),
        }
    }

    pub fn status(&self, cached: bool) -> Result<Status, String> {
        let what = if cached { "status --json --cached" } else { "status --json" };
        let text = match self {
            Source::Fixtures(dir) => read_fixture(&dir.join("status.json"))?,
            Source::Cli(argv) => {
                let mut args = vec!["status", "--json"];
                if cached {
                    args.push("--cached");
                }
                let timeout = if cached { 15 } else { 180 };
                let out = run_output(argv, &args, Duration::from_secs(timeout)).map_err(|e| format!("{what}: {e}"))?;
                match out.failure {
                    // An account that failed exits 1 and is in the JSON's accounts, with its error: the JSON stands. A
                    // document of another schema is refused for that, with both versions; anything else that can't be
                    // read is the process failure.
                    Some(failure) => {
                        return parse_status(&out.stdout).map_err(|e| match e {
                            DataError::Schema { .. } => format!("{what}: {e}"),
                            _ => format!("{what}: {failure}"),
                        });
                    }
                    None => out.stdout,
                }
            }
        };
        parse_status(&text).map_err(|e| format!("{what}: {e}"))
    }

    pub fn show(&self, key: &str, url: &str) -> Result<Show, String> {
        let text = match self {
            Source::Fixtures(dir) => {
                let name = fixture_name(key);
                if !dir.join("show").join(&name).is_file() {
                    return Err(format!("show --json: no fixture show/{name}"));
                }
                read_fixture(&dir.join("show").join(name))?
            }
            Source::Cli(argv) => {
                let target = if url.is_empty() { key } else { url };
                run(argv, &["show", target, "--json"], Duration::from_secs(90)).map_err(|e| format!("show: {e}"))?
            }
        };
        parse_show(&text).map_err(|e| format!("show --json: {e}"))
    }
}

/// `github.com/acme/widgets#813` → `github.com_acme_widgets_813.json`.
pub fn fixture_name(key: &str) -> String {
    let safe: String =
        key.chars().map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' { c } else { '_' }).collect();
    format!("{safe}.json")
}

fn read_fixture(path: &Path) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("fixture {}: {e}", path.display()))
}

/// Runs `argv + args` with a timeout and returns its stdout. stderr's last line explains a failure.
pub fn run(argv: &[String], args: &[&str], timeout: Duration) -> Result<String, String> {
    let out = run_output(argv, args, timeout)?;
    match out.failure {
        Some(failure) => Err(failure),
        None => Ok(out.stdout),
    }
}

/// What a command that ran to its end printed.
pub struct Output {
    pub stdout: String,
    /// Why it failed (a status other than 0, with stderr's last line), or `None`.
    pub failure: Option<String>,
}

/// Runs `argv + args` with a timeout. An error when it can't run or times out; else its stdout, and why it failed
/// when it exited with another status than 0.
pub fn run_output(argv: &[String], args: &[&str], timeout: Duration) -> Result<Output, String> {
    let (prog, lead) = argv.split_first().ok_or("GH_PR_REVIEW_BIN is empty")?;
    let mut child = Command::new(prog)
        .args(lead)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("cannot run {prog}: {e}"))?;
    let mut stdout = child.stdout.take().ok_or("no stdout")?;
    let mut stderr = child.stderr.take().ok_or("no stderr")?;
    let out = thread::spawn(move || {
        let mut s = String::new();
        stdout.read_to_string(&mut s).map(|_| s)
    });
    let err = thread::spawn(move || {
        let mut s = String::new();
        let _ = stderr.read_to_string(&mut s);
        s
    });
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("timed out after {}s", timeout.as_secs()));
            }
            Ok(None) => thread::sleep(Duration::from_millis(25)),
            Err(e) => return Err(e.to_string()),
        }
    };
    let stdout = out.join().map_err(|_| "stdout reader panicked")?.map_err(|e| e.to_string())?;
    let stderr = err.join().unwrap_or_default();
    let failure = (!status.success()).then(|| {
        let last = stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim();
        let code = status.code().map_or("a signal".to_string(), |c| format!("code {c}"));
        if last.is_empty() { format!("exited with {code}") } else { format!("exited with {code}: {last}") }
    });
    Ok(Output { stdout, failure })
}

/// Runs an effect in a worker thread; the result comes back on `tx`.
pub fn spawn(source: &Source, effect: Effect, tx: Sender<crate::Event>) {
    let source = source.clone();
    thread::spawn(move || match effect {
        Effect::LoadInitial => {
            let cached = source.status(true);
            if tx.send(crate::Event::Worker(WorkerMsg::Status { cached: true, result: cached })).is_err() {
                return;
            }
            let result = source.status(false);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Status { cached: false, result }));
        }
        Effect::Refresh => {
            let result = source.status(false);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Status { cached: false, result }));
        }
        Effect::LoadShow { key, url } => {
            let result = source.show(&key, &url);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Show { key, result }));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixtures() -> Source {
        Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures")))
    }

    #[test]
    fn bin_parsing() {
        assert_eq!(Source::from_bin(None), Source::Cli(vec!["gh".into(), "pr-review".into()]));
        assert_eq!(Source::from_bin(Some("  ")), Source::from_bin(None));
        assert_eq!(
            Source::from_bin(Some("/opt/x/gh-pr-review --flag")),
            Source::Cli(vec!["/opt/x/gh-pr-review".into(), "--flag".into()])
        );
        let manifest = concat!(env!("CARGO_MANIFEST_DIR"), "/Cargo.toml");
        assert_eq!(Source::from_bin(Some(manifest)), Source::Cli(vec![manifest.into()]));
    }

    #[test]
    fn every_fixture_parses() {
        let src = fixtures();
        let status = src.status(false).unwrap();
        assert_eq!(status.prs.len(), 14);
        let mut found = 0;
        for pr in &status.prs {
            let path =
                PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/show")).join(fixture_name(&pr.key));
            if path.exists() {
                let show = src.show(&pr.key, &pr.url).unwrap();
                assert_eq!(show.key, pr.key);
                assert_eq!(show.rounds.len(), pr.rounds.len(), "{}", pr.key);
                found += 1;
            } else {
                let err = src.show(&pr.key, &pr.url).unwrap_err();
                assert!(err.contains("fixture"), "{err}");
            }
        }
        assert!(found >= 10);
    }

    #[test]
    fn fixtures_cover_every_label_flag_and_link() {
        use crate::model::Label::*;
        let status = fixtures().status(true).unwrap();
        for label in [Ready, Early, Converging, NitLoop, Churning, Unknown, New, InReview, Stale] {
            assert!(status.prs.iter().any(|p| p.label == label), "{label:?}");
        }
        for flag in ["too-big", "approach-stuck", "ignored"] {
            assert!(status.prs.iter().any(|p| p.flags.iter().any(|f| f == flag)), "{flag}");
        }
        let old = status.prs.iter().find(|p| p.superseded_by.is_some()).unwrap();
        let new = status.find(old.superseded_by.as_deref().unwrap()).unwrap();
        assert_eq!(new.restart_of.as_deref(), Some(old.key.as_str()));
        assert!(old.rounds.iter().any(|r| r.is_rethink() && r.blocking.is_none()));
        assert!(status.accounts.iter().any(|a| !a.ok));
        for decision in ["stop", "nothing-new"] {
            assert!(
                status.prs.iter().any(|p| p.loop_check.as_ref().and_then(|c| c.decision.as_deref()) == Some(decision))
            );
        }
    }

    /// The `show` fixtures hold every shape of round record the CLI prints today.
    #[test]
    fn show_fixtures_cover_every_record_shape() {
        use crate::model::{Blocking, FindingStatus, Label};
        let src = fixtures();
        let status = src.status(true).unwrap();
        let shows: Vec<_> = status.prs.iter().filter_map(|p| src.show(&p.key, &p.url).ok()).collect();
        let records: Vec<_> = shows.iter().flat_map(|s| s.rounds.iter()).collect();
        for source in ["model", "parsed", "backfill"] {
            assert!(records.iter().any(|r| r.source.as_deref() == Some(source)), "{source}");
        }
        for mode in ["full", "incremental", "rebased"] {
            assert!(records.iter().any(|r| r.mode.as_deref() == Some(mode)), "{mode}");
        }
        for status in [FindingStatus::New, FindingStatus::Open, FindingStatus::Fixed, FindingStatus::Declined] {
            assert!(records.iter().any(|r| r.findings().iter().any(|f| f.status == status)), "{status:?}");
        }
        // One later round with fixed, declined, regressed and Later findings together.
        assert!(records.iter().any(|r| {
            let has = |s| r.findings().iter().any(|f| f.status == s);
            has(FindingStatus::Fixed)
                && has(FindingStatus::Declined)
                && has(FindingStatus::Regressed)
                && !r.later.is_empty()
        }));
        assert!(records.iter().any(|r| r.findings().iter().any(|f| f.unverified)));
        assert!(records.iter().any(|r| r.findings().iter().any(|f| f.title.is_none())));
        assert!(records.iter().any(|r| r.blocking() == Blocking::Unknown && !r.has_findings_list()));
        assert!(records.iter().any(|r| r.blocking() != Blocking::Unknown && r.findings_dropped));
        assert!(records.iter().any(|r| r.blocking() == Blocking::NoReview));
        assert!(records.iter().any(|r| r.ready_overridden));
        assert!(records.iter().any(|r| r.forced));
        assert!(records.iter().any(|r| r.loop_state.as_ref().and_then(|l| l.label) == Some(Label::NitLoop)));
        assert!(shows.iter().any(|s| !s.ignored.is_empty()));
        // Each show agrees with its status entry: the same rounds, counts and label.
        for show in &shows {
            let pr = status.find(&show.key).unwrap();
            let summary: Vec<Blocking> = pr.blocking_series();
            let records: Vec<Blocking> = show.rounds.iter().map(|r| r.blocking()).collect();
            assert_eq!(summary, records, "{}", show.key);
            if let Some(d) = &show.decision {
                assert_eq!(pr.loop_check.as_ref().and_then(|c| c.label), d.label, "{}", show.key);
            }
        }
    }

    #[test]
    fn schema_mismatch_in_a_fixture_is_refused() {
        let src = Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/bad")));
        let err = src.status(false).unwrap_err();
        assert!(err.contains("schema 2") && err.contains("schema 1"), "{err}");
    }

    /// `status` exits 1 when an account failed, and still prints the JSON: the other accounts' PRs, and the failed
    /// one in `accounts` with its error.
    #[cfg(unix)]
    #[test]
    fn a_status_that_exits_1_with_json_is_read() {
        let json = r#"{"schema":1,"accounts":[{"host":"h","user":"a","ok":true,"error":null},
            {"host":"h","user":"b","ok":false,"error":"no token"}],"prs":[{"key":"h/o/r#1"}]}"#;
        let script = format!("printf '%s\\n' '{}'; echo 'Error: b failed' >&2; exit 1", json.replace('\n', " "));
        let src = Source::Cli(vec!["sh".into(), "-c".into(), script]);
        let status = src.status(false).unwrap();
        assert_eq!(status.prs.len(), 1);
        assert_eq!(status.accounts.iter().filter(|a| !a.ok).count(), 1);
        // Without JSON on stdout, the failure is the error.
        let src = Source::Cli(vec!["sh".into(), "-c".into(), "echo 'Error: no cache' >&2; exit 1".into()]);
        assert_eq!(src.status(true).unwrap_err(), "status --json --cached: exited with code 1: Error: no cache");
        // show prints nothing when it fails, and is strict.
        let src = Source::Cli(vec!["sh".into(), "-c".into(), r#"echo '{"schema":1}'; exit 1"#.into()]);
        assert_eq!(src.show("h/o/r#1", "").unwrap_err(), "show: exited with code 1");
    }

    /// A status of another schema that exits 1 (an account failed) is refused for its schema, with both versions, not
    /// only for the exit status; stdout that is no versioned JSON keeps the process failure.
    #[cfg(unix)]
    #[test]
    fn a_schema_mismatch_that_exits_1_names_both_versions() {
        let src = Source::Cli(vec!["sh".into(), "-c".into(), r#"echo '{"schema":2,"prs":[]}'; exit 1"#.into()]);
        let err = src.status(false).unwrap_err();
        assert!(err.contains("schema 2") && err.contains("schema 1"), "{err}");
        let src = Source::Cli(vec!["sh".into(), "-c".into(), "echo 'not json'; echo 'Error: down' >&2; exit 1".into()]);
        assert_eq!(src.status(false).unwrap_err(), "status --json: exited with code 1: Error: down");
    }

    #[cfg(unix)]
    #[test]
    fn runs_a_command_and_reports_failures() {
        let sh = vec!["sh".to_string(), "-c".to_string()];
        assert_eq!(run(&sh, &["printf ok"], Duration::from_secs(5)).unwrap(), "ok");
        let err = run(&sh, &["echo nope >&2; exit 3"], Duration::from_secs(5)).unwrap_err();
        assert_eq!(err, "exited with code 3: nope");
        let err = run(&sh, &["sleep 5"], Duration::from_millis(200)).unwrap_err();
        assert!(err.contains("timed out"), "{err}");
        let err = run(&["/nonexistent/gh-pr-review".to_string()], &[], Duration::from_secs(1)).unwrap_err();
        assert!(err.starts_with("cannot run"), "{err}");
    }
}
