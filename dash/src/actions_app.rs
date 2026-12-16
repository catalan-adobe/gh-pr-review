//! The app's side of a PR's actions: `a` (a brief, then the agent), `w` (a shell), `d` (the delta in the pager), `e`
//! (the finding in the editor), `o` (the browser), `y` (the clipboard), `x` and `:unmute` (the config's ignore list;
//! `:mute-stale`, many keys at once, is in `mute_stale.rs`).
//!
//! The programs that take the terminal over (`a`, `w`, `d`, `e`) are left in `App::handover` for the event loop, which
//! hands the terminal to them (`handover.rs`) and tells the app how they ended (`handover_done`). What needs the CLI or
//! a file (the brief: `show --json`, then the file; the delta: `gh pr-review delta`) runs in a worker first, behind a
//! dialog that Cancel closes; the browser and the clipboard run in a worker, detached from the terminal.

use crate::actions;
use crate::app::{App, Effect, Mode, Tab, WorkerMsg};
use crate::handover::{Outcome, Program};
use crate::ignore;
use crate::jobs_app::Dialog;
use crate::model::{Finding, Pr, PrRef, listed_findings};
use std::ffi::OsString;
use std::path::PathBuf;

/// The programs a PR's actions run, from the environment: `$SHELL`, `$EDITOR`, `$PAGER`, the OS (for the browser) and
/// `PATH` (for the clipboard).
#[derive(Debug, Clone, Default)]
pub struct Tools {
    pub shell: Option<String>,
    pub editor: Option<String>,
    pub pager: Option<String>,
    pub os: String,
    pub path: Option<OsString>,
    /// The terminal the dashboard runs in, for `a`'s new tab.
    pub term: crate::tab::TermContext,
}

impl Tools {
    pub fn from_env() -> Tools {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
        Tools {
            shell: var("SHELL"),
            editor: var("EDITOR"),
            pager: var("PAGER"),
            os: std::env::consts::OS.into(),
            path: std::env::var_os("PATH"),
            term: crate::tab::TermContext::from_env(),
        }
    }
}

/// A program for the event loop to hand the terminal to; `what` names it in the message after it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Handover {
    pub program: Program,
    pub what: String,
    /// `gh pr-review session --error-file`: why the session did not start, when it did not (`a`, `w`, `e`).
    pub error_file: Option<PathBuf>,
    /// Said after the program's end, on the message line.
    pub note: Option<String>,
    /// The shepherd's inbox is read again after it (`E`: the draft's text changed).
    pub reads_inbox: bool,
}

/// What the message line says after the editor: the review worktree is the tool's.
pub const EDITOR_NOTE: &str =
    "the next round or preview resets the review worktree: commit and push from your own clone";

/// `a`: the brief to write for the agent (`show --json` as the PR's account, then the file in the PR's folder).
#[derive(Debug, Clone)]
pub struct BriefRequest {
    pub id: u64,
    pub pr: Box<Pr>,
    /// The PR's folder in the state folder.
    pub dir: PathBuf,
    pub now: i64,
}

impl PartialEq for BriefRequest {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

impl Eq for BriefRequest {}

/// `d`: `gh pr-review delta <url> --color`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeltaRequest {
    pub id: u64,
    pub key: String,
    pub url: String,
}

/// A program that runs detached from the terminal (the browser, the clipboard), with `stdin` as its input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Detached {
    pub argv: Vec<String>,
    pub stdin: Option<String>,
    /// For the message when it fails: "open the browser".
    pub what: String,
}

/// `x`, `:unmute` and `:mute-stale`: what to do with the config's ignore list, in a worker (the disk may be slow: a
/// home folder on a network volume).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IgnoreOp {
    /// `x`: add the PR's key.
    Add(String),
    /// `:unmute`'s choice: remove the entry.
    Remove(String),
    /// `:unmute`: the entries, to choose from.
    List,
    /// `:mute-stale`'s choice: add the keys, in one edit.
    AddAll(Vec<String>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IgnoreRequest {
    pub id: u64,
    pub path: PathBuf,
    pub op: IgnoreOp,
}

/// What the worker did with the ignore list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IgnoreAnswer {
    Edit(ignore::Edit),
    Entries(Vec<String>),
    /// How many keys `AddAll` added (the others were there).
    Added(usize),
}

/// Runs an ignore-list request: for the worker.
pub fn ignore_work(req: &IgnoreRequest) -> Result<IgnoreAnswer, String> {
    match &req.op {
        IgnoreOp::Add(key) => ignore::add(&req.path, key).map(IgnoreAnswer::Edit),
        IgnoreOp::Remove(entry) => ignore::remove(&req.path, entry).map(IgnoreAnswer::Edit),
        IgnoreOp::List => ignore::entries(&req.path).map(IgnoreAnswer::Entries),
        IgnoreOp::AddAll(keys) => ignore::add_all(&req.path, keys).map(IgnoreAnswer::Added),
    }
}

/// Why an action needs the review worktree, for the dialog that says there is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NeedsWorktree {
    Agent,
    Shell,
    Editor,
}

impl NeedsWorktree {
    pub fn what(self) -> &'static str {
        match self {
            NeedsWorktree::Agent => "ask an agent",
            NeedsWorktree::Shell => "open a shell",
            NeedsWorktree::Editor => "open the finding",
        }
    }

    /// The dialog's first words: "Ask an agent".
    pub fn heading(self) -> &'static str {
        match self {
            NeedsWorktree::Agent => "Ask an agent",
            NeedsWorktree::Shell => "Open a shell",
            NeedsWorktree::Editor => "Open the finding",
        }
    }

    /// The button that starts it, in the dialog that warns about the worktree.
    pub fn open(self) -> &'static str {
        match self {
            NeedsWorktree::Agent => "Ask the agent",
            NeedsWorktree::Shell => "Open the shell",
            NeedsWorktree::Editor => "Open",
        }
    }
}

impl App {
    /// The PR's review worktree, when it is there; else the dialog that says why the action can't run.
    fn worktree_or_say(&mut self, key: &str, need: NeedsWorktree) -> Option<(Pr, PathBuf)> {
        let pr = self.status.as_ref()?.find(key)?.clone();
        match pr.worktree.as_deref().map(PathBuf::from) {
            Some(path) if path.is_dir() => Some((pr, path)),
            path => {
                let path = path.map(|p| p.display().to_string());
                self.set_dialog(Some(Dialog::NoWorktree { key: pr.key.clone(), need, path }));
                None
            }
        }
    }

    // ── a ───────────────────────────────────────────────────────────────────

    /// `a` on the selected PR.
    pub(crate) fn ask_agent(&mut self) {
        let Some(key) = self.selected.clone() else { return };
        self.ask_agent_for(&key);
    }

    /// `a`, also from the loop check's stop: the dialog that says the review worktree is the tool's, then the brief
    /// (behind a dialog), then the agent, in the review worktree.
    pub(crate) fn ask_agent_for(&mut self, key: &str) {
        self.ask_session(key, NeedsWorktree::Agent);
    }

    /// `a` and `w` ask first: the review worktree is the tool's, the next round or preview resets it, and a round or
    /// preview of the PR is refused while the program runs.
    fn ask_session(&mut self, key: &str, need: NeedsWorktree) {
        let Some((pr, path)) = self.worktree_or_say(key, need) else { return };
        self.set_dialog(Some(Dialog::Session { key: pr.key, need, path: path.display().to_string(), selected: 0 }));
    }

    /// The dialog's Open: the agent's brief, or the shell.
    pub(crate) fn open_session(&mut self, key: &str, need: NeedsWorktree) {
        match need {
            NeedsWorktree::Agent => self.write_brief_for(key),
            NeedsWorktree::Shell => self.start_shell(key),
            NeedsWorktree::Editor => {}
        }
    }

    /// The program `argv` in the PR's review worktree, through `gh pr-review session` (under the PR's locks, the
    /// worktree checked under them), or, with `--fixtures` (no CLI), in the worktree directly. `error_file`: the
    /// session says why it did not start in a file, for the message line; else on its stderr (a new tab's).
    fn session_handover(
        &self,
        pr: &Pr,
        worktree: PathBuf,
        argv: Vec<String>,
        what: String,
        error_file: bool,
    ) -> Handover {
        let Some(cli) = &self.cli else {
            return Handover {
                program: Program { argv, cwd: Some(worktree), ..Program::default() },
                what,
                ..Default::default()
            };
        };
        let url = if pr.url.is_empty() { crate::cli::pr_url(&pr.key) } else { pr.url.clone() };
        let error_file = if error_file { actions::session_error_file() } else { None };
        let mut full = cli.clone();
        full.extend(["session".to_string(), url]);
        if let Some(f) = &error_file {
            full.extend(["--error-file".to_string(), f.display().to_string()]);
        }
        full.push("--".into());
        full.extend(argv);
        Handover { program: Program { argv: full, ..Program::default() }, what, error_file, ..Handover::default() }
    }

    /// Where `a`'s agent opens (`dash.launcher`): `None`, this terminal; else the new tab's launcher. An error when
    /// the config names a terminal that is not there.
    pub fn agent_tab(&self) -> Result<Option<crate::tab::Launcher>, String> {
        let launcher = &self.config.launcher;
        crate::tab::choose(
            launcher.kind,
            launcher.agent.as_deref(),
            &self.tools.term,
            &self.tools.os,
            self.tools.path.as_deref(),
        )
    }

    /// The agent's brief: `show --json`, then the file, behind a dialog. None for a command that can't run, or a
    /// place it can't open in.
    fn write_brief_for(&mut self, key: &str) {
        if let Err(e) = actions::substitute(&self.config.agent.command, &actions::PLACEHOLDERS) {
            self.warn(format!("dash.agent.command: {e}"));
            return;
        }
        // Before the brief: a tab that can't open is said at once, with no brief written for it.
        match self.agent_tab() {
            Err(e) => {
                self.warn(e);
                return;
            }
            Ok(Some(tab)) => {
                if let Err(e) = self.tab_context(tab.place()) {
                    self.warn(e);
                    return;
                }
            }
            Ok(None) => {}
        }
        let Some((pr, _)) = self.worktree_or_say(key, NeedsWorktree::Agent) else { return };
        let Some(root) = self.state_root.clone() else {
            self.warn("No state folder (HOME is not set): nowhere to write the brief");
            return;
        };
        let dir = match actions::pr_state_dir(&root, &pr.key) {
            Ok(d) => d,
            Err(e) => {
                self.warn(e);
                return;
            }
        };
        let id = self.next_check_id;
        self.next_check_id += 1;
        let short = pr.pr_ref().short();
        self.set_dialog(Some(Dialog::Working {
            id,
            title: format!(" Ask an agent about {short} "),
            text: format!("Reading the PR's history (show --json) and writing the brief{}", self.theme.ellipsis()),
        }));
        let now = crate::jobs_app::unix_now();
        self.effects.push(Effect::Brief(BriefRequest { id, pr: Box::new(pr), dir, now }));
    }

    /// The brief is written (or not): the agent, in the review worktree, takes the terminal or opens in a new tab.
    fn brief_written(&mut self, id: u64, key: &str, result: Result<PathBuf, String>) {
        if !self.working_on(id) {
            return;
        }
        self.set_dialog(None);
        let brief = match result {
            Ok(path) => path,
            Err(e) => {
                self.warn(format!("Could not write the brief: {e}"));
                return;
            }
        };
        let Some((pr, worktree)) = self.worktree_or_say(key, NeedsWorktree::Agent) else { return };
        let (argv, env) = match actions::agent_command(&self.config.agent.command, &brief, &worktree, &pr.key, &pr.url)
        {
            Ok(c) => c,
            Err(e) => {
                self.warn(e);
                return;
            }
        };
        let tab = match self.agent_tab() {
            Ok(tab) => tab,
            Err(e) => {
                self.warn(e);
                return;
            }
        };
        let what = format!("the agent (brief: {})", brief.display());
        let mut h = self.session_handover(&pr, worktree.clone(), argv, what, tab.is_none());
        h.program.env = env;
        let Some(launcher) = tab else {
            self.handover = Some(h);
            return;
        };
        // The new tab's shell starts where its terminal says (herdr, WezTerm: the worktree) and with its server's
        // environment, not the dashboard's: the session starts as it would here, in the dashboard's folder (a relative
        // CLI path is the dashboard's, not a file of the PR's worktree), with its PATH and its state folder.
        let (cwd, path) = match self.tab_context(launcher.place()) {
            Ok(c) => c,
            Err(e) => {
                self.warn(e);
                return;
            }
        };
        let mut program = h.program;
        if program.cwd.is_none() {
            program.cwd = cwd;
        }
        if let Some(path) = path {
            program.env.push(("PATH".into(), path));
        }
        if let Some(root) = &self.state_root {
            program.env.push(("GH_PR_REVIEW_STATE".into(), root.display().to_string()));
        }
        self.effects.push(Effect::Tab(crate::tab::TabRequest {
            launcher,
            program,
            label: format!("agent {}", pr.pr_ref().short()),
            worktree,
            key: pr.key.clone(),
            what: "the agent".into(),
        }));
    }

    /// What the new tab's script sets that the dashboard has and the tab may not: with the CLI, the dashboard's folder,
    /// where the session starts (without, the agent goes to the worktree itself); and the dashboard's PATH. An error,
    /// for the message line, when one of them is not UTF-8: the script, text, can't hold it.
    fn tab_context(&self, place: &str) -> Result<(Option<PathBuf>, Option<String>), String> {
        let fail = |why: String| {
            format!("Could not open the agent in {place}: {why} (dash.launcher.type \"inline\" runs it here)")
        };
        let cwd = match &self.cli {
            None => None,
            Some(_) => {
                let cwd = std::env::current_dir().map_err(|e| fail(format!("the dashboard's folder: {e}")))?;
                if cwd.to_str().is_none() {
                    return Err(fail("the dashboard's folder is not UTF-8".into()));
                }
                Some(cwd)
            }
        };
        let path = match self.tools.path.as_ref().map(|p| p.to_str()) {
            Some(Some(p)) => Some(p.to_string()),
            Some(None) => return Err(fail("the dashboard's PATH is not UTF-8".into())),
            None => None,
        };
        Ok((cwd, path))
    }

    /// The new tab is open (or not): say where, and that the PR's rounds wait for the agent.
    fn tab_opened(&mut self, key: &str, place: &str, result: Result<(), String>) {
        let short = PrRef::parse(key).short();
        match result {
            Ok(()) => self
                .info(format!("The agent is open in {place}: a round or preview of {short} is refused until it ends")),
            Err(e) => self.warn(format!("Could not open the agent in {place}: {e}")),
        }
    }

    /// Whether the dialog on screen waits for the worker's answer `id`.
    fn working_on(&self, id: u64) -> bool {
        matches!(&self.dialog, Some(Dialog::Working { id: current, .. }) if *current == id)
    }

    // ── w and e ─────────────────────────────────────────────────────────────

    /// `w`: `$SHELL` in the review worktree, once the dialog that warns about it is confirmed.
    pub(crate) fn open_shell(&mut self) {
        let Some(key) = self.selected.clone() else { return };
        self.ask_session(&key, NeedsWorktree::Shell);
    }

    fn start_shell(&mut self, key: &str) {
        let Some((pr, worktree)) = self.worktree_or_say(key, NeedsWorktree::Shell) else { return };
        let argv = actions::shell_argv(self.tools.shell.as_deref());
        self.handover = Some(self.session_handover(&pr, worktree, argv, "the shell".into(), true));
    }

    /// The finding the Findings tab's cursor is on.
    pub fn selected_finding(&self) -> Option<Finding> {
        let Some(crate::app::ShowState::Loaded(show, _)) = self.selected_show() else { return None };
        let latest = show.latest_code_review()?;
        listed_findings(latest).into_iter().nth(self.finding_cursor()).map(|(_, f)| f)
    }

    /// `e`: `$EDITOR` on the selected finding's file and line, in the review worktree.
    pub(crate) fn edit_finding(&mut self) {
        if self.tab != Tab::Findings || !self.detail_visible() {
            self.info("e opens the selected finding: 3 shows the Findings tab, tab then j/k selects one");
            return;
        }
        let Some(finding) = self.selected_finding() else {
            self.info("No finding selected");
            return;
        };
        let Some(path) = finding.file.clone().filter(|f| !f.is_empty()) else {
            self.info(format!("{} names no file", finding.id.as_deref().unwrap_or("This finding")));
            return;
        };
        let Some(file) = actions::worktree_file(&path) else {
            self.warn(format!("{path} is not a path inside the review worktree: not opened"));
            return;
        };
        let Some(key) = self.selected.clone() else { return };
        let Some((pr, worktree)) = self.worktree_or_say(&key, NeedsWorktree::Editor) else { return };
        let real = match actions::verified_file(&worktree, &file) {
            Ok(p) => p,
            Err(e) => {
                self.warn(format!("Not opened: {e}"));
                return;
            }
        };
        let argv = actions::editor_argv(self.tools.editor.as_deref(), &real.display().to_string(), finding.line);
        let mut h = self.session_handover(&pr, worktree, argv, "the editor".into(), true);
        h.note = Some(EDITOR_NOTE.into());
        self.handover = Some(h);
    }

    // ── d ───────────────────────────────────────────────────────────────────

    /// `d`: `gh pr-review delta` (behind a dialog), then the pager.
    pub(crate) fn show_delta(&mut self) {
        let Some(pr) = self.selected_pr() else { return };
        if pr.rounds.is_empty() {
            let short = pr.pr_ref().short();
            self.info(format!("{short} has no round yet: no delta"));
            return;
        }
        let (key, url, short) = (pr.key.clone(), pr.url.clone(), pr.pr_ref().short());
        let url = if url.is_empty() { crate::cli::pr_url(&key) } else { url };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.set_dialog(Some(Dialog::Working {
            id,
            title: format!(" Delta of {short} "),
            text: format!("Reading what changed since the last round (gh pr-review delta){}", self.theme.ellipsis()),
        }));
        self.effects.push(Effect::Delta(DeltaRequest { id, key, url }));
    }

    fn delta_read(&mut self, id: u64, result: Result<PathBuf, String>) {
        if !self.working_on(id) {
            // Cancelled: nobody reads it.
            if let Ok(path) = result {
                let _ = std::fs::remove_file(path);
            }
            return;
        }
        self.set_dialog(None);
        match result {
            Ok(path) => {
                let argv = actions::pager_argv(self.tools.pager.as_deref());
                let program = Program { argv, stdin_file: Some(path), ..Program::default() };
                self.handover = Some(Handover { program, what: "the pager".into(), ..Default::default() });
            }
            Err(e) => self.warn(e),
        }
    }

    // ── o and y ─────────────────────────────────────────────────────────────

    fn selected_url(&self) -> Option<String> {
        let pr = self.selected_pr()?;
        Some(if pr.url.is_empty() { crate::cli::pr_url(&pr.key) } else { pr.url.clone() })
    }

    /// `o`: the PR in the browser, detached.
    pub(crate) fn open_browser(&mut self) {
        let Some(url) = self.selected_url() else { return };
        let Some(argv) = actions::open_argv(&self.tools.os, &url) else {
            self.warn(format!("Not a web address: {url}"));
            return;
        };
        self.info(format!("Opening {url}"));
        self.effects.push(Effect::Detached(Detached { argv, stdin: None, what: "open the browser".into() }));
    }

    /// `y`: the PR's URL to the clipboard: OSC 52 to the terminal, and the clipboard command when there is one.
    pub(crate) fn copy_url(&mut self) {
        let Some(url) = self.selected_url() else { return };
        self.alerts.push(actions::osc52(&url));
        let path = self.tools.path.clone();
        if let Some(argv) = actions::copy_argv(|c| actions::on_path(c, path.as_deref())) {
            let what = format!("copy with {}", argv[0]);
            self.effects.push(Effect::Detached(Detached { argv, stdin: Some(url.clone()), what }));
        }
        self.push_toast(crate::jobs::Toast { text: format!("Copied {url}"), level: crate::jobs::Level::Good });
    }

    // ── x and :unmute ───────────────────────────────────────────────────────

    /// `x`: asks before adding the PR to the config's ignore list.
    pub(crate) fn ask_mute(&mut self) {
        let Some(key) = self.selected.clone() else { return };
        let Some(path) = self.config_path.clone() else {
            self.warn("No config file (HOME is not set)");
            return;
        };
        self.set_dialog(Some(Dialog::Mute { key, path: path.display().to_string(), selected: 0 }));
    }

    /// The confirm's Mute: the worker adds the key; the answer says how it went (`ignore_answered`).
    pub(crate) fn mute(&mut self, key: &str) {
        let Some(path) = self.config_path.clone() else { return };
        self.ignore_request(path, IgnoreOp::Add(key.to_string()));
    }

    /// `:unmute`: the worker reads the ignore list (behind a dialog that Cancel closes), to pick the entry to remove.
    pub(crate) fn open_unmute(&mut self) {
        let Some(path) = self.config_path.clone() else {
            self.warn("No config file (HOME is not set)");
            return;
        };
        let id = self.ignore_request(path.clone(), IgnoreOp::List);
        self.set_dialog(Some(Dialog::Working {
            id,
            title: " Unmute ".into(),
            text: format!("Reading the ignore list of {}{}", path.display(), self.theme.ellipsis()),
        }));
    }

    /// `:unmute`'s choice: the worker removes the entry.
    pub(crate) fn unmute(&mut self, entry: &str) {
        let Some(path) = self.config_path.clone() else { return };
        self.ignore_request(path, IgnoreOp::Remove(entry.to_string()));
    }

    fn ignore_request(&mut self, path: PathBuf, op: IgnoreOp) -> u64 {
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.effects.push(Effect::Ignore(IgnoreRequest { id, path, op }));
        id
    }

    /// The worker's answer: a refresh only after an edit that changed the list. The list for `:unmute` opens only while
    /// its dialog waits for it: once Cancel closed it, a late answer opens nothing.
    fn ignore_answered(&mut self, id: u64, op: IgnoreOp, result: Result<IgnoreAnswer, String>) {
        let path = self.config_path.clone().unwrap_or_default();
        match (op, result) {
            (IgnoreOp::List, result) => {
                if !self.working_on(id) {
                    return;
                }
                self.set_dialog(None);
                match result {
                    Ok(IgnoreAnswer::Entries(entries)) if entries.is_empty() => {
                        self.info(format!("The ignore list of {} is empty", path.display()))
                    }
                    Ok(IgnoreAnswer::Entries(entries)) => {
                        self.unmute_entries = entries;
                        self.unmute_selected = 0;
                        self.mode = Mode::Unmute;
                    }
                    Ok(_) => {}
                    Err(e) => self.warn(e),
                }
            }
            (IgnoreOp::Add(key), result) => {
                let short = PrRef::parse(&key).short();
                match result {
                    Ok(IgnoreAnswer::Edit(ignore::Edit::AlreadyThere)) => {
                        self.info(format!("{key} is in the ignore list already"))
                    }
                    Ok(IgnoreAnswer::Edit(ignore::Edit::Added)) => {
                        self.info(format!(
                            "Muted {short}: {key} is in the ignore list of {} (:unmute undoes)",
                            path.display()
                        ));
                        self.refresh_after_config();
                    }
                    Ok(_) => {}
                    Err(e) => self.warn(format!("Could not mute {short}: {e}")),
                }
            }
            (IgnoreOp::Remove(entry), result) => match result {
                Ok(IgnoreAnswer::Edit(ignore::Edit::Removed)) => {
                    self.info(format!("Unmuted {entry}: the next refresh lists what it hid"));
                    self.refresh_after_config();
                }
                Ok(IgnoreAnswer::Edit(_)) => self.info(format!("{entry} is not in the ignore list any more")),
                Ok(_) => {}
                Err(e) => self.warn(format!("Could not unmute {entry}: {e}")),
            },
            (IgnoreOp::AddAll(keys), result) => {
                let result = result.map(|a| if let IgnoreAnswer::Added(n) = a { n } else { 0 });
                self.mute_all_answered(id, &keys, result)
            }
        }
    }

    /// The ignore list changed: `status` reads it again (after the one running, if any).
    pub(crate) fn refresh_after_config(&mut self) {
        if self.refreshing {
            self.refresh_again = true;
        } else {
            self.start_refresh();
        }
    }

    // ── what the workers and the handover tell ──────────────────────────────

    pub(crate) fn actions_msg(&mut self, msg: WorkerMsg) {
        match msg {
            WorkerMsg::Brief { id, key, result } => self.brief_written(id, &key, result),
            WorkerMsg::Delta { id, result } => self.delta_read(id, result),
            WorkerMsg::Detached { what, result: Err(e) } => self.warn(format!("Could not {what}: {e}")),
            WorkerMsg::Ignore { id, op, result } => self.ignore_answered(id, op, result),
            WorkerMsg::Tab { key, place, result } => self.tab_opened(&key, place, result),
            _ => {}
        }
    }

    /// The program the terminal was handed to has ended: say how. A session that did not start says why (its error
    /// file), and its error file is removed.
    pub fn handover_done(&mut self, h: &Handover, outcome: &Outcome) {
        if h.reads_inbox {
            self.read_inbox();
        }
        // The delta's file, read.
        if let Some(path) = &h.program.stdin_file {
            let _ = std::fs::remove_file(path);
        }
        if let Some(file) = &h.error_file {
            let why = std::fs::read_to_string(file).unwrap_or_default();
            let _ = std::fs::remove_file(file);
            let lines: Vec<&str> = why.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
            if let Some(line) = lines.iter().find(|l| l.starts_with("Error: ")).or(lines.last()) {
                self.warn(format!("Could not run {}: {}", h.what, line.strip_prefix("Error: ").unwrap_or(line)));
                return;
            }
        }
        let (mut text, error) = outcome.describe(&h.what);
        if let Some(note) = &h.note {
            text.push_str(&format!(" · {note}"));
        }
        if error { self.warn(text) } else { self.info(text) }
    }
}
