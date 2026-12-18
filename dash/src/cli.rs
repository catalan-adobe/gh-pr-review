//! Runs `gh pr-review` (or reads fixtures) in worker threads.
//!
//! `GH_PR_REVIEW_BIN` names the CLI: a path to the script, or a command line such as the
//! default `gh pr-review`. With `--fixtures <dir>` the dashboard reads `<dir>/status.json`,
//! `<dir>/show/<key>.json` and `<dir>/inbox.json` instead, for development and demos.

use crate::app::{Effect, WorkerMsg};
use crate::jobs::{CheckAnswer, SavedPreview};
use crate::model::{
    DataError, Inbox, LoopDecision, Poll, Show, Status, parse_inbox, parse_poll, parse_show, parse_status,
};
use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::sync::mpsc::{self, Sender};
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
        self.status_with(cached, false)
    }

    /// `status --json --all` (`--cached` too when `cached`): the stale and ignored PRs listed, for `:mute-stale`. The
    /// fixtures' `status.json` is that view already.
    pub fn status_all(&self, cached: bool) -> Result<Status, String> {
        self.status_with(cached, true)
    }

    fn status_with(&self, cached: bool, all: bool) -> Result<Status, String> {
        let mut args = vec!["status", "--json"];
        if cached {
            args.push("--cached");
        }
        if all {
            args.push("--all");
        }
        let what = args.join(" ");
        let text = match self {
            Source::Fixtures(dir) => read_fixture(&dir.join("status.json"))?,
            Source::Cli(argv) => {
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

    /// `show <PR> --json`, as `account` (`-u`) when it is given. The PR is named by its URL, made from the key when
    /// there is none.
    pub fn show(&self, key: &str, url: &str, account: Option<&str>) -> Result<Show, String> {
        let text = match self {
            Source::Fixtures(dir) => {
                let name = fixture_name(key);
                if !dir.join("show").join(&name).is_file() {
                    return Err(format!("show --json: no fixture show/{name}"));
                }
                read_fixture(&dir.join("show").join(name))?
            }
            Source::Cli(argv) => {
                let target = if url.is_empty() { pr_url(key) } else { url.to_string() };
                let plain = ["show", target.as_str(), "--json"];
                let timeout = Duration::from_secs(90);
                match account.filter(|a| !a.is_empty()) {
                    None => run(argv, &plain, timeout),
                    Some(login) => match run(argv, &["show", &target, "--json", "-u", login], timeout) {
                        // A login gh does not store: its token comes from the environment (GH_TOKEN), which -u can't
                        // select, and which the active account then uses. As before, without -u.
                        Err(e) if e.contains("no gh login for") => run(argv, &plain, timeout),
                        other => other,
                    },
                }
                .map_err(|e| format!("show: {e}"))?
            }
        };
        parse_show(&text).map_err(|e| format!("show --json: {e}"))
    }

    /// `shepherd inbox --json`: each pending draft with what approving it posts, exactly (`preview`, the CLI's), and
    /// its revision. With fixtures, `<dir>/inbox.json`.
    pub fn inbox(&self) -> Result<Inbox, String> {
        let what = "shepherd inbox --json";
        let text = match self {
            Source::Fixtures(dir) => read_fixture(&dir.join("inbox.json"))?,
            Source::Cli(argv) => run(argv, &["shepherd", "inbox", "--json"], Duration::from_secs(30))
                .map_err(|e| format!("{what}: {e}"))?,
        };
        parse_inbox(&text).map_err(|e| format!("{what}: {e}"))
    }

    /// `poll --since <etags>`: whether GitHub's notifications changed since the poll that gave `since` (empty: the
    /// first poll, which only takes them in). An account that failed exits 1 and is in the JSON's accounts, with its
    /// error: the JSON stands. `None` with fixtures: there is nothing to poll.
    pub fn poll(&self, since: &BTreeMap<String, String>) -> Result<Option<Poll>, String> {
        let argv = match self {
            Source::Fixtures(_) => return Ok(None),
            Source::Cli(argv) => argv,
        };
        let since = serde_json::to_string(since).map_err(|e| format!("poll: {e}"))?;
        let out = run_output(argv, &["poll", "--since", &since], Duration::from_secs(60))
            .map_err(|e| format!("poll: {e}"))?;
        match out.failure {
            // A CLI from before poll reads `poll` as a PR, and refuses the option.
            Some(failure) if failure.contains("Unknown option: --since") => {
                Err("this gh-pr-review has no poll: gh extension upgrade pr-review".into())
            }
            Some(failure) => parse_poll(&out.stdout).map(Some).map_err(|e| match e {
                DataError::Schema { .. } => format!("poll: {e}"),
                _ => format!("poll: {failure}"),
            }),
            None => parse_poll(&out.stdout).map(Some).map_err(|e| format!("poll: {e}")),
        }
    }

    /// `shepherd approve <id> --revision <revision> -y` (it posts, as the proposal's account, only the draft whose
    /// revision was shown) or `shepherd reject <id> [--reason <text>]`: a short command, not a job. Its answer is the
    /// line it ends with (`Applied <id>: <URLs>`, `Rejected <id>: …`); a failure is its last line on stderr (`Not
    /// posted: … The proposal is stale: …`), `changed` when approve exits `APPROVE_CHANGED` (the draft is not the one
    /// shown: nothing posted).
    pub fn shepherd(&self, op: &crate::inbox_app::ShepherdOp) -> Result<String, ShepherdFailure> {
        use crate::inbox_app::ShepherdOp;
        let argv = match self {
            Source::Fixtures(_) => return Err("the shepherd needs the CLI, not --fixtures".into()),
            Source::Cli(argv) => argv,
        };
        let args: Vec<&str> = match op {
            ShepherdOp::Approve { id, revision } => vec!["shepherd", "approve", id, "--revision", revision, "-y"],
            ShepherdOp::Reject { id, reason } if reason.trim().is_empty() => vec!["shepherd", "reject", id],
            ShepherdOp::Reject { id, reason } => vec!["shepherd", "reject", id, "--reason", reason],
        };
        // Approve reads the PR, its comments and posts: GitHub calls, under the PR's lock.
        let out = run_output(argv, &args, Duration::from_secs(180))?;
        if let Some(failure) = out.failure {
            // "exited with code 1: Not posted: …": the CLI's words say it.
            let text = match failure.split_once(": ") {
                Some((code, why)) if code.starts_with("exited with") => why.to_string(),
                _ => failure,
            };
            let changed = matches!(op, ShepherdOp::Approve { .. }) && out.code == Some(APPROVE_CHANGED);
            return Err(ShepherdFailure { text, changed });
        }
        let lines: Vec<&str> = out.stdout.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
        let done = lines.iter().rev().find(|l| l.starts_with("Applied ") || l.starts_with("Already applied"));
        Ok(done.or(lines.last()).map_or_else(String::new, |l| l.to_string()))
    }

    /// `delta <PR> --color` into the file `out`, as git prints it: bytes, not text (a hunk of a Latin-1 file is no
    /// UTF-8), straight from the CLI to the file, for the pager to read. What changed since the last round, from the
    /// PR's clone (no GitHub call, no `-u`). An error names what is missing (no clone, no round ref), as the CLI says it.
    pub fn delta(&self, url: &str, out: std::fs::File) -> Result<(), String> {
        let argv = match self {
            Source::Fixtures(_) => return Err("the delta needs the CLI, not --fixtures".into()),
            Source::Cli(argv) => argv,
        };
        let out = run_raw(argv, &["delta", url, "--color"], Duration::from_secs(60), Some(out))
            .map_err(|e| format!("delta: {e}"))?;
        match out.failure {
            None => Ok(()),
            Some(e) => Err(match e.split_once(": Error: ") {
                Some((_, why)) => format!("No delta: {why}"),
                None => format!("delta: {e}"),
            }),
        }
    }

    /// `--default-model`: the model a round runs with without `--model` (`GH_PR_REVIEW_MODEL`, else the CLI's own), 15 s
    /// at most. With fixtures, `<dir>/default-model.txt`.
    pub fn default_model(&self) -> Result<String, String> {
        let text = match self {
            Source::Fixtures(dir) => read_fixture(&dir.join("default-model.txt"))?,
            Source::Cli(argv) => {
                run(argv, &["--default-model"], Duration::from_secs(15)).map_err(|e| format!("--default-model: {e}"))?
            }
        };
        parse_default_model(&text).map_err(|e| format!("--default-model: {e}"))
    }

    fn read_preview(&self, url: &str, job: &str) -> Result<SavedPreview, String> {
        let Self::Cli(argv) = self else { return Err("Saved previews need the CLI".into()) };
        let json = run(argv, &["preview", url, job], Duration::from_secs(15))?;
        serde_json::from_str(&json).map_err(|e| format!("Invalid saved preview: {e}"))
    }

    /// `<PR> --check --json -u <account>`: the checks before a round, as the account that listed the PR. It exits
    /// 0 (run), 3 (stop), 5 (no new commits) or 8 (GitHub can't merge the PR as it is) with the decision as JSON,
    /// the merge check's answer in it; anything else is an error.
    ///
    /// The answer names who the job runs as, on the PR's host: that login, which the job gets as `-u` too, and which
    /// the CLI looks up on that host. A login gh does not store there (an environment token's) can't be named with
    /// `-u`, and without it the round would post as whichever account gh uses when it runs, which can be another one
    /// by then: the check fails, saying so, and no round starts. So does a PR no account lists.
    pub fn check(&self, key: &str, url: &str, account: Option<&str>) -> Result<CheckAnswer, String> {
        let argv = match self {
            Source::Fixtures(_) => return Err("the loop check needs the CLI, not --fixtures".into()),
            Source::Cli(argv) => argv,
        };
        let target = if url.is_empty() { pr_url(key) } else { url.to_string() };
        let host = crate::model::PrRef::parse(key).host.to_ascii_lowercase();
        let Some(login) = account.filter(|a| !a.is_empty()) else {
            return Err("no account lists this PR: can't tell who the round would post as".into());
        };
        let once = || -> Result<(i32, LoopDecision), String> {
            let args = [target.as_str(), "--check", "--json", "-u", login];
            let out = run_output(argv, &args, Duration::from_secs(90))?;
            match out.code {
                Some(code @ (0 | 3 | 5 | 8)) => {
                    let decision: LoopDecision =
                        serde_json::from_str(out.stdout.trim()).map_err(|e| format!("invalid JSON: {e}"))?;
                    Ok((code, decision))
                }
                _ => Err(out.failure.unwrap_or_else(|| "exited with code 0".into())),
            }
        };
        match once() {
            Ok((code, decision)) => Ok(CheckAnswer { code, decision, login: login.to_string(), host }),
            Err(e) if e.contains("no gh login for") => Err(format!(
                "no stored gh login for {login} on {host}: the round could post as another account; \
                 run gh auth login --hostname {host}"
            )),
            Err(e) => Err(format!("loop check: {e}")),
        }
    }
}

/// `--default-model`'s output (or the fixture's): one line, the model.
pub fn parse_default_model(text: &str) -> Result<String, String> {
    let mut lines = text.lines().map(str::trim).filter(|l| !l.is_empty());
    match (lines.next(), lines.next()) {
        (Some(m), None) => Ok(m.to_string()),
        (None, _) => Err("it printed no model".into()),
        (Some(_), Some(_)) => Err("it printed more than one line".into()),
    }
}

/// `github.com/acme/widgets#813` → `https://github.com/acme/widgets/pull/813`.
pub fn pr_url(key: &str) -> String {
    let r = crate::model::PrRef::parse(key);
    format!("https://{}/{}/{}/pull/{}", r.host, r.owner, r.repo, r.number)
}

/// `github.com/acme/widgets#813` → `github.com_acme_widgets_813.json`.
pub fn fixture_name(key: &str) -> String {
    let safe: String =
        key.chars().map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' { c } else { '_' }).collect();
    format!("{safe}.json")
}

/// `shepherd approve --revision`'s exit code when the draft changed since it was shown: nothing posted.
pub const APPROVE_CHANGED: i32 = 7;

/// Why `shepherd approve` or `reject` did not do it: the CLI's words, and whether approve found the draft changed since
/// it was shown (`APPROVE_CHANGED`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ShepherdFailure {
    pub text: String,
    pub changed: bool,
}

impl From<String> for ShepherdFailure {
    fn from(text: String) -> Self {
        ShepherdFailure { text, changed: false }
    }
}

impl From<&str> for ShepherdFailure {
    fn from(text: &str) -> Self {
        text.to_string().into()
    }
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
    /// The exit code; `None` when a signal ended it.
    pub code: Option<i32>,
    /// Why it failed (a status other than 0, with stderr's last line), or `None`.
    pub failure: Option<String>,
}

/// The process groups of the commands running now, so that shutdown can stop them (`stop_all`).
static RUNNING: Mutex<Vec<u32>> = Mutex::new(Vec::new());

/// How long a process group has between SIGTERM and SIGKILL.
const GRACE: Duration = Duration::from_millis(500);

#[cfg(unix)]
use crate::sys::{SIGKILL, SIGTERM, signal_group};

/// Stops the process group `pgid`: SIGTERM, so the CLI's traps clean up, then SIGKILL once `done` says the group let
/// go of the pipes, or after `GRACE`. Nothing when the group is gone.
#[cfg(unix)]
fn stop_group(pgid: u32, mut done: impl FnMut(Duration) -> bool) {
    if signal_group(pgid, SIGTERM) {
        let until = Instant::now() + GRACE;
        while !done(until.saturating_duration_since(Instant::now())) && Instant::now() < until {}
    }
    signal_group(pgid, SIGKILL);
}

/// Stops every command still running, with the processes it started: on shutdown.
pub fn stop_all() {
    let groups: Vec<u32> = RUNNING.lock().map(|mut r| r.drain(..).collect()).unwrap_or_default();
    #[cfg(unix)]
    for pgid in &groups {
        signal_group(*pgid, SIGTERM);
    }
    #[cfg(unix)]
    if !groups.is_empty() {
        thread::sleep(Duration::from_millis(100));
        for pgid in &groups {
            signal_group(*pgid, SIGKILL);
        }
    }
}

/// A command's process group in `RUNNING` while it runs.
struct Registered(u32);

impl Registered {
    fn new(pgid: u32) -> Registered {
        if let Ok(mut r) = RUNNING.lock() {
            r.push(pgid);
        }
        Registered(pgid)
    }
}

impl Drop for Registered {
    fn drop(&mut self) {
        if let Ok(mut r) = RUNNING.lock() {
            r.retain(|p| *p != self.0);
        }
    }
}

/// Runs `argv + args` with a timeout. An error when it can't run or times out, or when its stdout is no UTF-8 (the
/// commands that print JSON); else its stdout, and why it failed when it exited with another status than 0.
pub fn run_output(argv: &[String], args: &[&str], timeout: Duration) -> Result<Output, String> {
    let out = run_raw(argv, args, timeout, None)?;
    let stdout = String::from_utf8(out.stdout).map_err(|e| e.to_string())?;
    Ok(Output { stdout, code: out.code, failure: out.failure })
}

/// What a command that ran to its end printed, as bytes.
struct RawOutput {
    stdout: Vec<u8>,
    code: Option<i32>,
    failure: Option<String>,
}

/// Runs `argv + args` with a timeout, its stdout into `stdout_file` when given (then `stdout` is empty), else read.
///
/// The command runs in a process group of its own (Unix), the whole of which is supervised: `gh` runs the extension,
/// which runs subshells, jq and more `gh` calls. At the deadline the group is stopped (SIGTERM, then SIGKILL), not only
/// the command. When the command exits, what is left of its group is stopped too, so a child that keeps stdout open
/// can't hold the result; reading the pipes is bound by the deadline as well.
fn run_raw(
    argv: &[String],
    args: &[&str],
    timeout: Duration,
    stdout_file: Option<std::fs::File>,
) -> Result<RawOutput, String> {
    let (prog, lead) = argv.split_first().ok_or("GH_PR_REVIEW_BIN is empty")?;
    let mut cmd = Command::new(prog);
    let to_file = stdout_file.is_some();
    cmd.args(lead).args(args).stdin(Stdio::null()).stderr(Stdio::piped());
    cmd.stdout(match stdout_file {
        Some(f) => Stdio::from(f),
        None => Stdio::piped(),
    });
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    let mut child = cmd.spawn().map_err(|e| format!("cannot run {prog}: {e}"))?;
    let pgid = child.id();
    let _registered = Registered::new(pgid);
    let deadline = Instant::now() + timeout;

    // Each pipe is read to its end in a thread, which sends it here: (stdout?, its bytes).
    let (tx, rx) = mpsc::channel::<(bool, std::io::Result<Vec<u8>>)>();
    for (is_out, pipe) in [
        (true, child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
        (false, child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>)),
    ] {
        // stdout into a file: nothing to read.
        if is_out && to_file {
            let _ = tx.send((true, Ok(Vec::new())));
            continue;
        }
        let mut pipe = pipe.ok_or("no pipe")?;
        let tx = tx.clone();
        thread::spawn(move || {
            let mut buf = Vec::new();
            let r = pipe.read_to_end(&mut buf).map(|_| buf);
            let _ = tx.send((is_out, r));
        });
    }
    drop(tx);
    let (mut stdout, mut stderr) = (None, None);
    let take = |wait: Duration, stdout: &mut Option<_>, stderr: &mut Option<_>| {
        if let Ok((is_out, r)) = rx.recv_timeout(wait.max(Duration::from_millis(1))) {
            if is_out { *stdout = Some(r) } else { *stderr = Some(r) }
        }
        stdout.is_some() && stderr.is_some()
    };

    let mut status = None;
    let mut group_stopped = false;
    loop {
        if status.is_none() {
            status = child.try_wait().map_err(|e| e.to_string())?;
        }
        if status.is_some() && !group_stopped {
            // The command is done: what is left of its group has nothing more to say.
            group_stopped = true;
            #[cfg(unix)]
            stop_group(pgid, |wait| take(wait, &mut stdout, &mut stderr));
        }
        if status.is_some() && stdout.is_some() && stderr.is_some() {
            break;
        }
        let now = Instant::now();
        if now >= deadline {
            #[cfg(unix)]
            stop_group(pgid, |wait| {
                std::thread::sleep(wait.min(Duration::from_millis(20)));
                matches!(child.try_wait(), Ok(Some(_)))
            });
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!("timed out after {}s", timeout.as_secs_f64().ceil() as u64));
        }
        take((deadline - now).min(Duration::from_millis(25)), &mut stdout, &mut stderr);
    }
    let status = status.expect("the loop ends on an exit status");
    let stdout = stdout.expect("read").map_err(|e| e.to_string())?;
    let stderr = String::from_utf8_lossy(&stderr.expect("read").unwrap_or_default()).into_owned();
    let failure = (!status.success()).then(|| {
        let last = stderr.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("").trim();
        let code = status.code().map_or("a signal".to_string(), |c| format!("code {c}"));
        if last.is_empty() { format!("exited with {code}") } else { format!("exited with {code}: {last}") }
    });
    Ok(RawOutput { stdout, code: status.code(), failure })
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
        Effect::Poll(req) => {
            let result = source.poll(&req.since);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Poll { id: req.id, result }));
        }
        Effect::LoadShow(req) => {
            let result = source.show(&req.key, &req.url, req.account.as_deref());
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Show { id: req.id, key: req.key, result }));
        }
        Effect::Check(req) => {
            let result = source.check(&req.key, &req.url, req.account.as_deref());
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Check { id: req.id, result: Box::new(result) }));
        }
        Effect::ReadPreview { id, url, job } => {
            let result = source.read_preview(&url, &job);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::PreviewRead { id, result }));
        }
        Effect::Brief(req) => {
            let pr = &req.pr;
            let result = source.show(&pr.key, &pr.url, pr.account.as_deref()).and_then(|show| {
                let text = crate::actions::brief(pr, &show, req.now);
                crate::actions::write_brief(&req.dir, req.now, &text).map_err(|e| format!("{}: {e}", req.dir.display()))
            });
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Brief { id: req.id, key: req.pr.key.clone(), result }));
        }
        Effect::Delta(req) => {
            // A private file (0600), removed once the pager is done (or when the delta fails, or nobody waits for it).
            let result = match crate::actions::private_temp_file("delta") {
                Err(e) => Err(format!("delta: no file for it: {e}")),
                Ok((path, file)) => match source.delta(&req.url, file) {
                    Ok(()) => Ok(path),
                    Err(e) => {
                        let _ = std::fs::remove_file(&path);
                        Err(e)
                    }
                },
            };
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Delta { id: req.id, result }));
        }
        Effect::Ignore(req) => {
            let result = crate::actions_app::ignore_work(&req);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Ignore { id: req.id, op: req.op, result }));
        }
        Effect::Stale(id) => {
            crate::mute_stale::read_stale(&source, id, |msg| tx.send(crate::Event::Worker(msg)).is_ok());
        }
        Effect::Inbox(id) => {
            let result = source.inbox();
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Inbox { id, result }));
        }
        Effect::Shepherd(req) => {
            let result = source.shepherd(&req.op);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Shepherd { id: req.id, op: req.op, result }));
        }
        Effect::Organize(req) => {
            let (result, lanes) = crate::organize_app::organize_work(&req);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Organize { id: req.id, op: req.op, result, lanes }));
        }
        Effect::Lanes(req) => {
            let result = crate::organize_app::lanes_work(&req);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Lanes { id: req.id, result }));
        }
        Effect::DefaultModel => {
            let result = source.default_model();
            let _ = tx.send(crate::Event::Worker(WorkerMsg::DefaultModel(result)));
        }
        Effect::SaveModel(req) => {
            let result = crate::run_model::save_work(&req);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Model { id: req.id, model: req.model, result }));
        }
        Effect::Detached(d) => {
            let result = run_detached(&d.argv, d.stdin.as_deref());
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Detached { what: d.what, result }));
        }
        Effect::Tab(req) => {
            let result = crate::tab::open(&req);
            let _ = tx.send(crate::Event::Worker(WorkerMsg::Tab { key: req.key, place: req.launcher.place(), result }));
        }
    });
}

/// Runs a program away from the terminal (the browser, the clipboard): no terminal for stdin, stdout or stderr, a
/// process group of its own; `stdin` is its input. Waits for it: an error when it can't start or fails.
pub fn run_detached(argv: &[String], stdin: Option<&str>) -> Result<(), String> {
    use std::io::Write;
    let (prog, args) = argv.split_first().ok_or("no command")?;
    let mut cmd = Command::new(prog);
    cmd.args(args).stdout(Stdio::null()).stderr(Stdio::null());
    cmd.stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() });
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    let mut child = cmd.spawn().map_err(|e| format!("cannot run {prog}: {e}"))?;
    if let (Some(text), Some(mut pipe)) = (stdin, child.stdin.take()) {
        let _ = pipe.write_all(text.as_bytes());
    }
    let status = child.wait().map_err(|e| e.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("{prog} exited with {}", status.code().map_or("a signal".into(), |c| format!("code {c}"))))
    }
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
                let show = src.show(&pr.key, &pr.url, None).unwrap();
                assert_eq!(show.key, pr.key);
                assert_eq!(show.rounds.len(), pr.rounds.len(), "{}", pr.key);
                found += 1;
            } else {
                let err = src.show(&pr.key, &pr.url, None).unwrap_err();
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
        let shows: Vec<_> = status.prs.iter().filter_map(|p| src.show(&p.key, &p.url, None).ok()).collect();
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

    /// The inbox fixture: each draft's preview, each text's marker its id; it agrees with the status fixture's
    /// `shepherd_pending`.
    #[test]
    fn the_inbox_fixture_reads_with_its_texts() {
        let src = fixtures();
        let inbox = src.inbox().unwrap();
        let status = src.status(true).unwrap();
        assert!(!inbox.pending().is_empty());
        for p in inbox.pending() {
            assert!(p.approvable(), "{}", p.id);
            for step in p.preview.as_ref().unwrap() {
                let body = step.body.as_deref().unwrap();
                assert!(body.ends_with(&format!("<!-- gh-pr-review shepherd id={} -->", p.id)), "{}", p.id);
            }
            assert!(status.find(&p.key).is_some(), "{}", p.key);
        }
        for pr in &status.prs {
            assert_eq!(pr.shepherd_pending as usize, inbox.for_pr(&pr.key).len(), "{}", pr.key);
        }
        assert!(inbox.pending().iter().any(|p| p.action == "issue.follow-ups" && p.issue_title.is_some()));
        let bad = Source::Fixtures(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/bad")));
        assert!(bad.inbox().unwrap_err().contains("inbox.json"));
    }

    /// The inbox from the CLI: what each draft posts is the CLI's preview (a draft whose text it could not render has
    /// none, and can't be approved); another schema is refused, with both versions.
    #[cfg(unix)]
    #[test]
    fn the_inbox_from_the_cli() {
        let dir = TempDir::new("inbox");
        let json = r#"{"schema":1,"proposals":[{"id":"a","key":"h/o/r#1","state":"pending","md_path":"/x/a.md",
            "risk":"low","revision":"r1","preview":[{"kind":"comment","target":"h/o/r#1","body":"Hello"}]},
            {"id":"b","key":"h/o/r#2","state":"pending","md_path":"/x/gone.md","risk":"low","revision":null,"preview":null}]}"#;
        std::fs::write(dir.0.join("inbox.json"), json).unwrap();
        let script = format!(r#"[ "$*" = "shepherd inbox --json" ] || exit 9; cat '{}/inbox.json'"#, dir.0.display());
        let src = Source::Cli(vec!["sh".into(), "-c".into(), script, "gh-pr-review".into()]);
        let inbox = src.inbox().unwrap();
        let a = inbox.find("a").unwrap();
        assert_eq!(a.preview.as_ref().unwrap()[0].body.as_deref(), Some("Hello"));
        assert!(a.approvable());
        assert!(!inbox.find("b").unwrap().approvable());
        std::fs::write(dir.0.join("inbox.json"), r#"{"schema":2,"proposals":[]}"#).unwrap();
        let err = src.inbox().unwrap_err();
        assert!(err.starts_with("shepherd inbox --json: schema 2") && err.contains("schema 1"), "{err}");
    }

    /// Approve and reject: the argv, the line they end with, and a failure in the CLI's words.
    #[cfg(unix)]
    #[test]
    fn approve_and_reject_run_the_cli() {
        use crate::inbox_app::ShepherdOp;
        let dir = TempDir::new("shepherd-cmd");
        let script = format!(
            r#"echo "$*" >>'{d}/calls'
            case "$3" in
            stale) echo "Not posted: the PR changed since the proposal (head). The proposal is stale: run it again." >&2; exit 1 ;;
            edited) echo "Not posted: the draft changed since it was shown (its revision is b now, not a): read it again." >&2; exit 7 ;;
            esac
            [ "$1 $2" = "shepherd approve" ] && {{ echo "Proposal $3: comment.nudge"; echo "──"; echo "Applied $3: https://h/o/r/pull/1#c1"; exit 0; }}
            echo "Rejected $3: not again""#,
            d = dir.0.display()
        );
        let src = Source::Cli(vec!["sh".into(), "-c".into(), script, "gh-pr-review".into()]);
        let calls = || std::fs::read_to_string(dir.0.join("calls")).unwrap_or_default();
        let approve = |id: &str| ShepherdOp::Approve { id: id.into(), revision: "a".into() };
        assert_eq!(src.shepherd(&approve("r-1")).unwrap(), "Applied r-1: https://h/o/r/pull/1#c1");
        let reject = |reason: &str| ShepherdOp::Reject { id: "r-2".into(), reason: reason.into() };
        assert_eq!(src.shepherd(&reject("not now, it's 'early'")).unwrap(), "Rejected r-2: not again");
        assert_eq!(src.shepherd(&reject(" ")).unwrap(), "Rejected r-2: not again");
        assert_eq!(
            calls(),
            "shepherd approve r-1 --revision a -y\nshepherd reject r-2 --reason not now, it's 'early'\nshepherd reject r-2\n"
        );
        let err = src.shepherd(&approve("stale")).unwrap_err();
        assert!(
            err.text.starts_with("Not posted: the PR changed") && err.text.contains("stale") && !err.changed,
            "{err:?}"
        );
        // Exit 7: the draft changed since it was shown.
        let err = src.shepherd(&approve("edited")).unwrap_err();
        assert!(err.changed && err.text.starts_with("Not posted: the draft changed since it was shown"), "{err:?}");
        assert!(fixtures().shepherd(&approve("x")).unwrap_err().text.contains("--fixtures"));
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
        assert_eq!(src.show("h/o/r#1", "", None).unwrap_err(), "show: exited with code 1");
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

    /// `poll --since <etags>`: the ETags as one JSON argument; its JSON on 0, and on 1 (an account failed); a CLI
    /// from before poll is told apart; fixtures have nothing to poll.
    #[cfg(unix)]
    #[test]
    fn poll_gives_the_etags_and_reads_its_json() {
        let dir = TempDir::new("poll");
        let answer = r#"{"schema":1,"changed":true,"interval":60,"etags":{"github.com me":"\"e1\""},"accounts":[{"host":"github.com","user":"me","ok":true,"changed":true,"error":null}]}"#;
        let script =
            format!("printf '%s\\n' \"$@\" >'{}/args'; echo '{answer}'; exit \"${{CODE:-0}}\"", dir.0.display());
        let src = Source::Cli(vec!["sh".into(), "-c".into(), script.clone(), "gh-pr-review".into()]);
        let since = BTreeMap::from([("github.com me".to_string(), "\"e0\"".to_string())]);
        let poll = src.poll(&since).unwrap().unwrap();
        assert!(poll.changed);
        assert_eq!(poll.interval, Some(60));
        assert_eq!(poll.etags["github.com me"], "\"e1\"");
        let args = std::fs::read_to_string(dir.0.join("args")).unwrap();
        assert_eq!(args, "poll\n--since\n{\"github.com me\":\"\\\"e0\\\"\"}\n");
        // An account failed: exit 1, the JSON stands.
        let failing = Source::Cli(vec!["sh".into(), "-c".into(), format!("CODE=1; {script}"), "gh-pr-review".into()]);
        assert!(failing.poll(&BTreeMap::new()).unwrap().is_some());
        // Exit 1 without JSON: the CLI's words.
        let down = Source::Cli(vec!["sh".into(), "-c".into(), "echo 'Error: down' >&2; exit 1".into()]);
        assert_eq!(down.poll(&BTreeMap::new()).unwrap_err(), "poll: exited with code 1: Error: down");
        // A CLI from before poll: `poll` is a PR to it, and --since an unknown option.
        let old = Source::Cli(vec![
            "sh".into(),
            "-c".into(),
            "echo 'Unknown option: --since  (try --help)' >&2; exit 1".into(),
        ]);
        assert_eq!(
            old.poll(&BTreeMap::new()).unwrap_err(),
            "this gh-pr-review has no poll: gh extension upgrade pr-review"
        );
        assert!(fixtures().poll(&BTreeMap::new()).unwrap().is_none());
    }

    /// A CLI that logs each call's arguments, one call per line, and prints a `show --json`; with `-u nobody` it fails
    /// as `use_gh_user` does for a login gh does not store.
    #[cfg(unix)]
    fn logging_cli(dir: &TempDir) -> Source {
        let script = format!(
            r#"echo "$*" >>'{}/calls'
            case " $* " in *" -u nobody "*) echo "Error: no gh login for 'nobody' — see: gh auth status" >&2; exit 1 ;; esac
            echo '{{"schema":1,"key":"h/o/r#1","rounds":[]}}'"#,
            dir.0.display()
        );
        Source::Cli(vec!["sh".into(), "-c".into(), script, "gh-pr-review".into()])
    }

    /// `show` runs as the account that listed the PR (`-u <login>`), on the PR's URL (made from the key when the list
    /// has none); a login gh does not store (an environment token's) falls back to the active account, as before.
    #[cfg(unix)]
    #[test]
    fn show_runs_as_the_prs_account() {
        let dir = TempDir::new("show-account");
        let src = logging_cli(&dir);
        let calls = || std::fs::read_to_string(dir.0.join("calls")).unwrap_or_default();
        src.show("ghe.example.com/o/r#1", "https://ghe.example.com/o/r/pull/1", Some("gm")).unwrap();
        assert_eq!(calls(), "show https://ghe.example.com/o/r/pull/1 --json -u gm\n");
        let _ = std::fs::remove_file(dir.0.join("calls"));
        src.show("github.com/o/r#2", "", None).unwrap();
        assert_eq!(calls(), "show https://github.com/o/r/pull/2 --json\n");
        let _ = std::fs::remove_file(dir.0.join("calls"));
        src.show("github.com/o/r#3", "https://github.com/o/r/pull/3", Some("nobody")).unwrap();
        assert_eq!(
            calls(),
            "show https://github.com/o/r/pull/3 --json -u nobody\nshow https://github.com/o/r/pull/3 --json\n"
        );
    }

    /// A fake `gh` in `dir`: `gh pr-review …` logs its arguments, fails for `-u nobody` as `use_gh_user` does for a
    /// login gh does not store, and answers the loop check with `dir/code`.
    #[cfg(unix)]
    fn fake_gh(dir: &TempDir) -> Source {
        use std::os::unix::fs::PermissionsExt;
        let script = format!(
            r#"#!/bin/sh
            d='{d}'
            shift
            echo "$*" >>"$d/calls"
            case " $* " in *" -u nobody "*) echo "Error: no gh login for 'nobody' on h — see: gh auth status" >&2; exit 1 ;; esac
            code=$(cat "$d/code"); [ "$code" = 1 ] && {{ echo 'Error: down' >&2; exit 1; }}
            echo '{{"next_round":3,"label":"churning","decision":"stop","reason":"two churning rounds"}}'; exit "$code""#,
            d = dir.0.display()
        );
        let gh = dir.0.join("gh");
        std::fs::write(&gh, script).unwrap();
        std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
        Source::Cli(vec![gh.display().to_string(), "pr-review".into()])
    }

    /// The loop check: its JSON on 0, 3 and 5, as the account that listed the PR; anything else is an error.
    #[cfg(unix)]
    #[test]
    fn the_loop_check_answers_with_its_code_and_account() {
        let dir = TempDir::new("check");
        let src = fake_gh(&dir);
        let calls = || std::fs::read_to_string(dir.0.join("calls")).unwrap_or_default();
        for code in [0, 3, 5] {
            std::fs::write(dir.0.join("code"), code.to_string()).unwrap();
            let a = src.check("h/o/r#1", "https://h/o/r/pull/1", Some("me")).unwrap();
            assert_eq!((a.code, a.decision.next_round), (code, Some(3)));
            assert_eq!((a.login.as_str(), a.host.as_str()), ("me", "h"));
        }
        assert_eq!(calls().lines().last(), Some("https://h/o/r/pull/1 --check --json -u me"));
        std::fs::write(dir.0.join("code"), "1").unwrap();
        assert_eq!(src.check("h/o/r#1", "", Some("me")).unwrap_err(), "loop check: exited with code 1: Error: down");
        let err = fixtures().check("h/o/r#1", "", None).unwrap_err();
        assert!(err.contains("--fixtures"), "{err}");
    }

    /// A login gh does not store on the PR's host: `-u` can't name it, and without it the round could post as another
    /// account; the check fails, saying so, and is not run again without `-u`. No account at all: refused, unasked.
    #[cfg(unix)]
    #[test]
    fn a_login_gh_does_not_store_is_refused() {
        let dir = TempDir::new("check-fallback");
        let src = fake_gh(&dir);
        std::fs::write(dir.0.join("code"), "0").unwrap();
        let calls = || std::fs::read_to_string(dir.0.join("calls")).unwrap_or_default();
        let err = src.check("ghe.example.com/o/r#1", "https://ghe.example.com/o/r/pull/1", Some("nobody")).unwrap_err();
        assert_eq!(
            err,
            "no stored gh login for nobody on ghe.example.com: the round could post as another account; \
             run gh auth login --hostname ghe.example.com"
        );
        assert_eq!(calls(), "https://ghe.example.com/o/r/pull/1 --check --json -u nobody\n");
        let err = src.check("ghe.example.com/o/r#1", "", None).unwrap_err();
        assert_eq!(err, "no account lists this PR: can't tell who the round would post as");
        assert_eq!(calls().lines().count(), 1, "checked without an account");
    }

    /// A folder for a test's files, removed at the end.
    #[cfg(unix)]
    struct TempDir(PathBuf);

    #[cfg(unix)]
    impl TempDir {
        fn new(name: &str) -> TempDir {
            let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            TempDir(dir)
        }

        /// The PID a command of the test wrote into `<name>`.
        fn pid(&self, name: &str) -> String {
            let path = self.0.join(name);
            for _ in 0..100 {
                if let Ok(pid) = std::fs::read_to_string(&path)
                    && !pid.trim().is_empty()
                {
                    return pid.trim().to_string();
                }
                thread::sleep(Duration::from_millis(20));
            }
            panic!("no pid in {}", path.display());
        }
    }

    #[cfg(unix)]
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Whether the process `pid` is gone, within 3 seconds (an orphan is reaped by init).
    #[cfg(unix)]
    fn gone(pid: &str) -> bool {
        for _ in 0..150 {
            let alive = Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success();
            if !alive {
                return true;
            }
            thread::sleep(Duration::from_millis(20));
        }
        let _ = Command::new("kill").args(["-9", pid]).status();
        false
    }

    /// A command that exits while a child it left in the background keeps its stdout open: it ends by the deadline
    /// with what the command printed, and the child is stopped.
    #[cfg(unix)]
    #[test]
    fn a_child_that_keeps_stdout_open_does_not_outlive_the_command() {
        let dir = TempDir::new("open-stdout");
        let script = format!("sleep 30 & echo $! >'{}/bg'; echo out", dir.0.display());
        let sh = vec!["sh".to_string(), "-c".to_string(), script];
        let start = Instant::now();
        let result = run(&sh, &[], Duration::from_secs(3));
        let took = start.elapsed();
        let bg = dir.pid("bg");
        assert!(took < Duration::from_secs(5), "took {took:?}");
        assert_eq!(result.as_deref(), Ok("out\n"));
        assert!(gone(&bg), "the background child {bg} is still running");
    }

    /// A command that hangs, with a child: both are stopped at the deadline.
    #[cfg(unix)]
    #[test]
    fn a_command_that_hangs_is_stopped_with_its_children() {
        let dir = TempDir::new("hang");
        let d = dir.0.display();
        let script = format!("echo $$ >'{d}/leader'; sleep 30 & echo $! >'{d}/bg'; sleep 30");
        let sh = vec!["sh".to_string(), "-c".to_string(), script];
        let start = Instant::now();
        let err = run(&sh, &[], Duration::from_millis(500)).unwrap_err();
        let took = start.elapsed();
        assert!(err.contains("timed out"), "{err}");
        assert!(took < Duration::from_secs(3), "took {took:?}");
        let (leader, bg) = (dir.pid("leader"), dir.pid("bg"));
        assert!(gone(&leader), "the command {leader} is still running");
        assert!(gone(&bg), "its child {bg} is still running");
    }

    /// The delta goes to its file as bytes (a Latin-1 hunk); a JSON command's stdout must be UTF-8.
    #[cfg(unix)]
    #[test]
    fn the_delta_is_bytes_json_is_utf8() {
        let dir = TempDir::new("delta-bytes");
        let src = Source::Cli(vec!["sh".into(), "-c".into(), r"printf 'caf\351\n'".into(), "gh-pr-review".into()]);
        let out = dir.0.join("delta");
        let file = std::fs::File::create(&out).unwrap();
        src.delta("https://h/o/r/pull/1", file).unwrap();
        assert_eq!(std::fs::read(&out).unwrap(), b"caf\xe9\n");
        let sh = vec!["sh".to_string(), "-c".to_string(), r"printf 'caf\351\n'".into()];
        assert!(run(&sh, &[], Duration::from_secs(5)).is_err(), "JSON commands stay strict");
        let src = Source::Cli(vec!["sh".into(), "-c".into(), "echo 'Error: no clone' >&2; exit 1".into()]);
        let file = std::fs::File::create(&out).unwrap();
        assert_eq!(src.delta("u", file).unwrap_err(), "No delta: no clone");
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
