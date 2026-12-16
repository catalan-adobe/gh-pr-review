//! `a`'s agent in a new tab of the terminal the dashboard runs in, when that terminal says how to open one
//! (`dash.launcher`, the design's phase D5, for the agent): a herdr tab, a tmux window, a WezTerm tab, an iTerm2 tab, or
//! what the template `dash.launcher.agent` opens. The dashboard then stays on screen; else the agent takes its
//! terminal, as the `inline` launcher does.
//!
//! No terminal-independent way to open a tab exists (no escape sequence, no common API): the environment tells which
//! multiplexer or terminal the dashboard runs in (`TermContext`), and each has its own command. `auto` takes the first
//! of `dash.launcher.agent`, herdr, tmux, WezTerm and iTerm2 that is there, so the innermost of a multiplexer and the
//! terminal around it (herdr or tmux in iTerm2). With both herdr and tmux, the environment can't tell which is inside
//! the other: herdr is taken, and `dash.launcher.type` names the other.
//!
//! The new tab runs a script, `sh <script>` (`script`): a private file (0600) that removes itself, sets the agent's
//! environment and runs `gh pr-review session <url> -- <agent>`, as the dashboard's own terminal would.
//! herdr types `exec sh <script>` into the new tab's shell to replace it, so herdr
//! closes the tab when the script exits instead of returning to a shell prompt. Without `--error-file`: a session
//! that can't start says why in the tab, which waits for Enter before closing. We don't use `herdr agent start`:
//! that starts an agent kind's own executable, outside the session (its locks) and `dash.agent.command`.

use crate::actions::{shell_quote, substitute, which};
use crate::config::LauncherType;
use crate::handover::Program;
use std::ffi::OsStr;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// `dash.launcher.agent`'s placeholders, and the environment variable each one reads (as `dash.agent.command`'s):
/// the agent's (`actions::PLACEHOLDERS`), then `{cmd}`, what the new tab runs (one shell word: `sh '<script>'`),
/// `{cwd}` (the review worktree) and `{title}` (`agent widgets#813`).
pub const LAUNCHER_PLACEHOLDERS: [(&str, &str); 8] = [
    ("brief", "GH_PR_REVIEW_BRIEF"),
    ("worktree", "GH_PR_REVIEW_WORKTREE"),
    ("pr", "GH_PR_REVIEW_PR"),
    ("url", "GH_PR_REVIEW_URL"),
    ("number", "GH_PR_REVIEW_NUMBER"),
    ("cmd", "GH_PR_REVIEW_CMD"),
    ("cwd", "GH_PR_REVIEW_CWD"),
    ("title", "GH_PR_REVIEW_TITLE"),
];

/// What the environment says about the terminal the dashboard runs in.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TermContext {
    /// `HERDR_ENV=1`: a herdr pane.
    pub herdr: bool,
    /// `$HERDR_WORKSPACE_ID`: the pane's workspace, where the tab goes (else the one herdr's UI shows).
    pub herdr_workspace: Option<String>,
    /// `$TMUX`: a tmux pane.
    pub tmux: bool,
    /// `$TMUX_PANE`: the new window goes after this pane's.
    pub tmux_pane: Option<String>,
    /// `$WEZTERM_PANE`: a WezTerm pane.
    pub wezterm: bool,
    /// `TERM_PROGRAM=iTerm.app` (tmux sets its own `TERM_PROGRAM`).
    pub iterm: bool,
    /// `$SSH_CONNECTION` or `$SSH_TTY`: another machine than the terminal's, where AppleScript would reach the wrong one.
    pub ssh: bool,
}

impl TermContext {
    pub fn from_env() -> TermContext {
        TermContext::from_vars(|k| std::env::var(k).ok())
    }

    /// From the variables `get` gives; an empty one is not set.
    pub fn from_vars(get: impl Fn(&str) -> Option<String>) -> TermContext {
        let var = |k: &str| get(k).filter(|v| !v.trim().is_empty());
        TermContext {
            herdr: var("HERDR_ENV").as_deref() == Some("1"),
            herdr_workspace: var("HERDR_WORKSPACE_ID"),
            tmux: var("TMUX").is_some(),
            tmux_pane: var("TMUX_PANE"),
            wezterm: var("WEZTERM_PANE").is_some(),
            iterm: var("TERM_PROGRAM").as_deref() == Some("iTerm.app"),
            ssh: var("SSH_CONNECTION").is_some() || var("SSH_TTY").is_some(),
        }
    }
}

/// How to open the new tab: the program (found on `PATH`) and what it needs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Launcher {
    /// `herdr tab create`, then `herdr pane run` in its pane.
    Herdr { bin: PathBuf, workspace: Option<String> },
    /// `tmux new-window`.
    Tmux { bin: PathBuf, pane: Option<String> },
    /// `wezterm cli spawn`.
    Wezterm { bin: PathBuf },
    /// `osascript`: iTerm2's `create tab with default profile command`.
    Iterm2 { bin: PathBuf },
    /// `dash.launcher.agent`, through `sh -c`.
    Command { template: String },
}

impl Launcher {
    /// Where the agent opens, for the messages: "a new herdr tab".
    pub fn place(&self) -> &'static str {
        match self {
            Launcher::Herdr { .. } => "a new herdr tab",
            Launcher::Tmux { .. } => "a new tmux window",
            Launcher::Wezterm { .. } => "a new WezTerm tab",
            Launcher::Iterm2 { .. } => "a new iTerm2 tab",
            Launcher::Command { .. } => "a new tab (dash.launcher.agent)",
        }
    }
}

/// Where `a`'s agent runs, as `dash.launcher` says: `None`, the dashboard's terminal (`inline`, `command` without an
/// agent template, or `auto` where no tab can be opened); else how to open a tab. An error when the type names a
/// terminal the dashboard can't use here (not in it, its program not on `path`): nothing runs, rather than in another
/// place than the config says.
pub fn choose(
    kind: LauncherType,
    template: Option<&str>,
    term: &TermContext,
    os: &str,
    path: Option<&OsStr>,
) -> Result<Option<Launcher>, String> {
    let command = || template.map(|t| Launcher::Command { template: t.to_string() });
    match kind {
        LauncherType::Inline => Ok(None),
        LauncherType::Command => Ok(command()),
        LauncherType::Auto => Ok(command().or_else(|| {
            [LauncherType::Herdr, LauncherType::Tmux, LauncherType::Wezterm, LauncherType::Iterm2]
                .into_iter()
                .find_map(|kind| detect(kind, term, os, path).ok())
        })),
        kind => detect(kind, term, os, path)
            .map(Some)
            .map_err(|why| format!("dash.launcher.type is {}, but {why}", name(kind))),
    }
}

fn name(kind: LauncherType) -> &'static str {
    match kind {
        LauncherType::Auto => "auto",
        LauncherType::Inline => "inline",
        LauncherType::Herdr => "herdr",
        LauncherType::Tmux => "tmux",
        LauncherType::Wezterm => "wezterm",
        LauncherType::Iterm2 => "iterm2",
        LauncherType::Command => "command",
    }
}

/// The launcher `kind`, when the dashboard runs in it and its program is on `path`; else why not.
fn detect(kind: LauncherType, term: &TermContext, os: &str, path: Option<&OsStr>) -> Result<Launcher, String> {
    let bin = |name: &str| which(name, path).ok_or_else(|| format!("{name} is not on PATH"));
    match kind {
        LauncherType::Herdr if !term.herdr => {
            Err("the dashboard does not run in a herdr pane (HERDR_ENV is not 1)".into())
        }
        LauncherType::Herdr => Ok(Launcher::Herdr { bin: bin("herdr")?, workspace: term.herdr_workspace.clone() }),
        LauncherType::Tmux if !term.tmux => Err("the dashboard does not run in tmux ($TMUX is not set)".into()),
        LauncherType::Tmux => Ok(Launcher::Tmux { bin: bin("tmux")?, pane: term.tmux_pane.clone() }),
        LauncherType::Wezterm if !term.wezterm => {
            Err("the dashboard does not run in WezTerm ($WEZTERM_PANE is not set)".into())
        }
        LauncherType::Wezterm => Ok(Launcher::Wezterm { bin: bin("wezterm")? }),
        LauncherType::Iterm2 if os != "macos" => Err("iTerm2 runs on macOS only".into()),
        LauncherType::Iterm2 if !term.iterm => {
            Err("the dashboard does not run in iTerm2 (TERM_PROGRAM is not iTerm.app)".into())
        }
        LauncherType::Iterm2 if term.ssh => {
            Err("the dashboard runs over SSH: AppleScript would open the tab on this machine, not the terminal's"
                .into())
        }
        LauncherType::Iterm2 => Ok(Launcher::Iterm2 { bin: bin("osascript")? }),
        LauncherType::Auto | LauncherType::Inline | LauncherType::Command => Err("not a terminal".into()),
    }
}

/// What the new tab runs, and where it goes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TabRequest {
    pub launcher: Launcher,
    /// `gh pr-review session <url> -- <agent>` (or, with `--fixtures`, the agent, its `cwd` the worktree), its
    /// environment the agent's placeholders.
    pub program: Program,
    /// The tab's name: `agent widgets#813`.
    pub label: String,
    pub worktree: PathBuf,
    /// The PR, for the message after.
    pub key: String,
    /// What the tab says when the program can't start: "the agent".
    pub what: String,
}

/// The dashboard's folder, `cwd` (`std::env::current_dir`), for the script's `cd`: an error when it can't be read or
/// is not UTF-8, as the script, text, can't hold it.
pub fn script_folder(cwd: std::io::Result<PathBuf>) -> Result<PathBuf, String> {
    let cwd = cwd.map_err(|e| format!("the dashboard's folder: {e}"))?;
    if cwd.to_str().is_none() {
        return Err("the dashboard's folder is not UTF-8".into());
    }
    Ok(cwd)
}

/// The dashboard's `PATH`, for the script to set: `None` when the dashboard has none; an error when it is not UTF-8.
pub fn script_path_var(path: Option<&OsStr>) -> Result<Option<String>, String> {
    match path.map(OsStr::to_str) {
        None => Ok(None),
        Some(Some(p)) => Ok(Some(p.to_string())),
        Some(None) => Err("the dashboard's PATH is not UTF-8".into()),
    }
}

/// The script the new tab runs as `sh <script>`: it removes itself, goes to `cwd`, exports `env`, and runs `argv`.
/// On a failed `cd`, a session that could not start (125), or a program that could not run (126, 127), it waits for
/// Enter before exiting with that status. ctrl+c and ctrl+\ are the program's: caught here with a handler that does
/// nothing (in the program, back to their default), so the script goes on to say how it ended.
pub fn script(program: &Program, what: &str) -> String {
    let one_line = |s: &str| s.replace(['\n', '\r'], " ");
    let mut s = String::from("#!/bin/sh\n");
    s.push_str(&format!("# gh-pr-review dash: {}, in a new tab. This file removes itself.\n", one_line(what)));
    s.push_str("rm -f -- \"$0\"\ntrap : INT QUIT\n");
    s.push_str(&format!(
        "startup_failure() {{\n\tprintf '\\n%s did not start (exit %s). Press Enter to close.\\n' {} \"$1\" >&2\n\tread -r _ || :\n\texit \"$1\"\n}}\n",
        shell_quote(&one_line(what))
    ));
    if let Some(cwd) = &program.cwd {
        s.push_str(&format!("cd -- {} || startup_failure \"$?\"\n", shell_quote(&cwd.display().to_string())));
    }
    for (k, v) in &program.env {
        s.push_str(&format!("{k}={}\nexport {k}\n", shell_quote(v)));
    }
    let argv: Vec<String> = program.argv.iter().map(|a| shell_quote(a)).collect();
    s.push_str(&argv.join(" "));
    s.push_str(
        "\nstatus=$?\ncase $status in\n125 | 126 | 127) startup_failure \"$status\" ;;\nesac\nexit \"$status\"\n",
    );
    s
}

/// Opens the tab (for a worker): writes the script in the temporary folder, then runs the launcher's commands. The
/// script is removed when they fail; else the tab removes it when it runs it.
pub fn open(req: &TabRequest) -> Result<(), String> {
    open_in(req, &std::env::temp_dir())
}

/// `open`, the script in the folder `dir`, made absolute first: the tab starts in another folder than the dashboard's
/// (a relative `TMPDIR` would name another file there).
pub fn open_in(req: &TabRequest, dir: &Path) -> Result<(), String> {
    let dir =
        std::path::absolute(dir).map_err(|e| format!("no folder for the tab's script ({}): {e}", dir.display()))?;
    let (path, mut file) =
        crate::actions::private_temp_file_in(&dir, "tab").map_err(|e| format!("no file for the tab's script: {e}"))?;
    let written = file.write_all(script(&req.program, &req.what).as_bytes()).and_then(|()| file.flush());
    drop(file);
    let result = written.map_err(|e| format!("{}: {e}", path.display())).and_then(|()| launch(req, &path));
    if result.is_err() {
        let _ = std::fs::remove_file(&path);
    }
    result
}

/// The launcher's commands for the script at `script`.
fn launch(req: &TabRequest, script: &Path) -> Result<(), String> {
    let command = format!("sh {}", shell_quote(&script.display().to_string()));
    match &req.launcher {
        Launcher::Herdr { bin, .. } => {
            let out = run(&herdr_create_argv(&req.launcher, &req.worktree, &req.label), &[])?;
            let pane = herdr_pane(&out)?;
            // `pane run` types into a shell; replace that shell so the pane ends with the script.
            run(
                &[bin.display().to_string(), "pane".into(), "run".into(), pane.clone(), format!("exec {command}")],
                &[],
            )
            .map_err(|e| format!("{e} (the new tab's pane {pane} is left open)"))?;
            Ok(())
        }
        Launcher::Command { template } => {
            let line = substitute(template, &LAUNCHER_PLACEHOLDERS).map_err(|e| format!("dash.launcher.agent: {e}"))?;
            // The agent's placeholders are in its environment already.
            let mut env = req.program.env.clone();
            env.extend([
                ("GH_PR_REVIEW_CMD".to_string(), command),
                ("GH_PR_REVIEW_CWD".to_string(), req.worktree.display().to_string()),
                ("GH_PR_REVIEW_TITLE".to_string(), req.label.clone()),
            ]);
            run(&["sh".into(), "-c".into(), line], &env).map(|_| ())
        }
        Launcher::Tmux { bin, pane } => {
            // `new-window -t` takes a window, not a pane (tmux: "can't specify pane here"): the pane's window first.
            let target = match pane {
                Some(p) => {
                    let out = run(&tmux_window_argv(bin, p), &[])?;
                    let target = out.trim().to_string();
                    if target.is_empty() {
                        return Err(format!("tmux gave no window for the pane {p}"));
                    }
                    Some(target)
                }
                None => None,
            };
            run(&tmux_argv(bin, target.as_deref(), script, &req.worktree, &req.label), &[]).map(|_| ())
        }
        launcher => {
            let argv = single_argv(launcher, script, &command, &req.worktree).ok_or("no command")?;
            run(&argv, &[]).map(|_| ())
        }
    }
}

/// `tmux display-message`: the window of the dashboard's pane, as `new-window -t` takes it (`$1:3`).
pub fn tmux_window_argv(bin: &Path, pane: &str) -> Vec<String> {
    let mut argv = vec![bin.display().to_string()];
    argv.extend(["display-message", "-p", "-t", pane, "#{session_id}:#{window_index}"].map(String::from));
    argv
}

/// `tmux new-window`: after the window `target` (the dashboard's), in its session; none, where tmux puts it.
pub fn tmux_argv(bin: &Path, target: Option<&str>, script: &Path, worktree: &Path, label: &str) -> Vec<String> {
    let mut argv = vec![bin.display().to_string(), "new-window".into()];
    if let Some(t) = target {
        argv.extend(["-a".into(), "-t".into(), t.to_string()]);
    }
    argv.extend(["-c".into(), worktree.display().to_string(), "-n".into(), label.into(), "sh".into()]);
    argv.push(script.display().to_string());
    argv
}

/// `herdr tab create`: in the dashboard's workspace, in the worktree, named `label`, focused.
pub fn herdr_create_argv(launcher: &Launcher, worktree: &Path, label: &str) -> Vec<String> {
    let Launcher::Herdr { bin, workspace } = launcher else { return Vec::new() };
    let mut argv = vec![bin.display().to_string(), "tab".into(), "create".into()];
    if let Some(w) = workspace {
        argv.extend(["--workspace".into(), w.clone()]);
    }
    argv.extend(["--cwd".into(), worktree.display().to_string(), "--label".into(), label.into(), "--focus".into()]);
    argv
}

/// The new tab's pane, from `herdr tab create`'s answer: `.result.root_pane.pane_id`.
pub fn herdr_pane(answer: &str) -> Result<String, String> {
    serde_json::from_str::<serde_json::Value>(answer)
        .ok()
        .and_then(|v| v["result"]["root_pane"]["pane_id"].as_str().map(String::from))
        .filter(|p| !p.is_empty())
        .ok_or_else(|| format!("herdr tab create answered no pane: {}", clip(answer)))
}

/// The AppleScript that opens iTerm2's tab, `item 1 of argv` its command. The application by its bundle ID: by name,
/// `"iTerm2"` does not resolve where the app is installed as `iTerm.app` (the script does not compile).
pub const ITERM_SCRIPT: [&str; 3] = [
    "on run argv",
    r#"tell application id "com.googlecode.iterm2" to tell current window to create tab with default profile command (item 1 of argv)"#,
    "end run",
];

/// The one command of WezTerm and iTerm2 that opens the tab and runs `sh <script>` in it (`command`, as one string,
/// for iTerm2). `None` for herdr, tmux and `launcher.agent`.
pub fn single_argv(launcher: &Launcher, script: &Path, command: &str, worktree: &Path) -> Option<Vec<String>> {
    let s = |x: &str| x.to_string();
    Some(match launcher {
        Launcher::Wezterm { bin } => vec![
            bin.display().to_string(),
            s("cli"),
            s("spawn"),
            s("--cwd"),
            worktree.display().to_string(),
            s("--"),
            s("sh"),
            script.display().to_string(),
        ],
        // The command as an argument of the script, not in its source: no AppleScript quoting.
        Launcher::Iterm2 { bin } => {
            let mut argv = vec![bin.display().to_string()];
            for line in ITERM_SCRIPT {
                argv.extend([s("-e"), s(line)]);
            }
            argv.push(s(command));
            argv
        }
        Launcher::Herdr { .. } | Launcher::Tmux { .. } | Launcher::Command { .. } => return None,
    })
}

/// Runs `argv` away from the terminal (no terminal for its stdin, stdout or stderr; a process group of its own), with
/// `env` added: its stdout, or why it failed (its stderr's message).
fn run(argv: &[String], env: &[(String, String)]) -> Result<String, String> {
    use std::os::unix::process::CommandExt;
    let (prog, args) = argv.split_first().ok_or("no command")?;
    let name = Path::new(prog).file_name().map_or(prog.clone(), |n| n.to_string_lossy().into_owned());
    let out = Command::new(prog)
        .args(args)
        .envs(env.iter().map(|(k, v)| (k, v)))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0)
        .output()
        .map_err(|e| format!("cannot run {name}: {e}"))?;
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    if out.status.success() {
        return Ok(stdout);
    }
    let stderr = String::from_utf8_lossy(&out.stderr);
    // herdr's errors are JSON: {"error": {"message": …}}.
    let why = serde_json::from_str::<serde_json::Value>(stderr.trim())
        .ok()
        .and_then(|v| v["error"]["message"].as_str().map(String::from))
        .unwrap_or_else(|| clip(if stderr.trim().is_empty() { &stdout } else { &stderr }));
    let code = out.status.code().map_or("a signal".into(), |c| format!("code {c}"));
    Err(if why.is_empty() { format!("{name} exited with {code}") } else { format!("{name} exited with {code}: {why}") })
}

/// `text`'s first line, at most 200 characters.
fn clip(text: &str) -> String {
    let line = text.trim().lines().next().unwrap_or_default();
    match line.char_indices().nth(200) {
        Some((i, _)) => format!("{}…", &line[..i]),
        None => line.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::os::unix::fs::PermissionsExt;

    fn vars(pairs: &[(&str, &str)]) -> TermContext {
        let map: BTreeMap<String, String> = pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        TermContext::from_vars(|k| map.get(k).cloned())
    }

    /// A folder with executables `names`, for `PATH`.
    fn bins(test: &str, names: &[&str]) -> PathBuf {
        let d = std::env::temp_dir().join(format!("gh-pr-review-dash-tab-{test}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        for n in names {
            std::fs::write(d.join(n), "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(d.join(n), std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        d
    }

    #[test]
    fn the_context_from_the_environment() {
        assert_eq!(vars(&[]), TermContext::default());
        let t = vars(&[("HERDR_ENV", "1"), ("HERDR_WORKSPACE_ID", "w2"), ("TMUX", "/tmp/tmux-501/default,1,0")]);
        assert!(t.herdr && t.tmux && !t.wezterm && !t.iterm && !t.ssh);
        assert_eq!(t.herdr_workspace.as_deref(), Some("w2"));
        assert!(!vars(&[("HERDR_ENV", "0")]).herdr);
        assert!(!vars(&[("TMUX", "")]).tmux, "empty is not set");
        let t = vars(&[("TERM_PROGRAM", "iTerm.app"), ("SSH_TTY", "/dev/ttys003"), ("WEZTERM_PANE", "4")]);
        assert!(t.iterm && t.ssh && t.wezterm);
        assert!(!vars(&[("TERM_PROGRAM", "tmux")]).iterm);
    }

    #[test]
    fn auto_takes_the_first_that_is_there() {
        let dir = bins("auto", &["herdr", "tmux", "wezterm", "osascript"]);
        let path = Some(dir.as_os_str());
        let all = TermContext {
            herdr: true,
            herdr_workspace: Some("w1".into()),
            tmux: true,
            tmux_pane: Some("%3".into()),
            wezterm: true,
            iterm: true,
            ssh: false,
        };
        let pick = |t: &TermContext, os: &str| choose(LauncherType::Auto, None, t, os, path).unwrap();
        assert_eq!(pick(&all, "macos"), Some(Launcher::Herdr { bin: dir.join("herdr"), workspace: Some("w1".into()) }));
        let t = TermContext { herdr: false, ..all.clone() };
        assert_eq!(pick(&t, "macos"), Some(Launcher::Tmux { bin: dir.join("tmux"), pane: Some("%3".into()) }));
        let t = TermContext { tmux: false, ..t };
        assert_eq!(pick(&t, "macos"), Some(Launcher::Wezterm { bin: dir.join("wezterm") }));
        let t = TermContext { wezterm: false, ..t };
        assert_eq!(pick(&t, "macos"), Some(Launcher::Iterm2 { bin: dir.join("osascript") }));
        assert_eq!(pick(&t, "linux"), None, "iTerm2 is macOS's");
        assert_eq!(pick(&TermContext { ssh: true, ..t.clone() }, "macos"), None, "over SSH: not iTerm2");
        assert_eq!(pick(&TermContext::default(), "macos"), None, "nothing: the dashboard's terminal");
        // A program that is not on PATH: the next.
        let few = bins("auto-few", &["tmux"]);
        assert!(matches!(
            choose(LauncherType::Auto, None, &all, "macos", Some(few.as_os_str())).unwrap(),
            Some(Launcher::Tmux { .. })
        ));
        // The agent template first.
        assert_eq!(
            choose(LauncherType::Auto, Some("x {cmd}"), &all, "macos", path).unwrap(),
            Some(Launcher::Command { template: "x {cmd}".into() })
        );
        assert_eq!(choose(LauncherType::Inline, Some("x {cmd}"), &all, "macos", path).unwrap(), None);
        // command: the template; none (a job template only): the dashboard's terminal.
        assert!(matches!(
            choose(LauncherType::Command, Some("x {cmd}"), &all, "macos", path).unwrap(),
            Some(Launcher::Command { .. })
        ));
        assert_eq!(choose(LauncherType::Command, None, &all, "macos", path).unwrap(), None);
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::remove_dir_all(few);
    }

    #[test]
    fn a_named_launcher_that_is_not_there_is_an_error() {
        let dir = bins("named", &["tmux"]);
        let path = Some(dir.as_os_str());
        let t = TermContext { herdr: true, tmux: true, ..TermContext::default() };
        // Named, tmux wins over herdr.
        assert!(matches!(choose(LauncherType::Tmux, None, &t, "linux", path).unwrap(), Some(Launcher::Tmux { .. })));
        assert_eq!(
            choose(LauncherType::Herdr, None, &t, "linux", path).unwrap_err(),
            "dash.launcher.type is herdr, but herdr is not on PATH"
        );
        assert_eq!(
            choose(LauncherType::Wezterm, None, &t, "linux", path).unwrap_err(),
            "dash.launcher.type is wezterm, but the dashboard does not run in WezTerm ($WEZTERM_PANE is not set)"
        );
        assert_eq!(
            choose(LauncherType::Iterm2, None, &t, "linux", path).unwrap_err(),
            "dash.launcher.type is iterm2, but iTerm2 runs on macOS only"
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn the_launchers_commands() {
        let script = Path::new("/tmp/s");
        let wt = Path::new("/r/wt");
        let tmux = Path::new("/b/tmux");
        assert_eq!(
            tmux_window_argv(tmux, "%3"),
            ["/b/tmux", "display-message", "-p", "-t", "%3", "#{session_id}:#{window_index}"]
        );
        assert_eq!(
            tmux_argv(tmux, Some("$1:2"), script, wt, "agent w#1"),
            ["/b/tmux", "new-window", "-a", "-t", "$1:2", "-c", "/r/wt", "-n", "agent w#1", "sh", "/tmp/s"]
        );
        assert_eq!(tmux_argv(tmux, None, script, wt, "l")[1..3], ["new-window", "-c"]);
        let wez = Launcher::Wezterm { bin: "/b/wezterm".into() };
        assert_eq!(
            single_argv(&wez, script, "", wt).unwrap(),
            ["/b/wezterm", "cli", "spawn", "--cwd", "/r/wt", "--", "sh", "/tmp/s"]
        );
        let iterm =
            single_argv(&Launcher::Iterm2 { bin: "/usr/bin/osascript".into() }, script, "sh '/tmp/s'", wt).unwrap();
        assert_eq!(iterm.last().unwrap(), "sh '/tmp/s'");
        assert!(iterm[4].starts_with(r#"tell application id "com.googlecode.iterm2" to "#), "{}", iterm[4]);
        assert!(iterm[4].ends_with("create tab with default profile command (item 1 of argv)"), "{}", iterm[4]);
        let herdr = Launcher::Herdr { bin: "/b/herdr".into(), workspace: Some("w1".into()) };
        assert!(single_argv(&herdr, script, "", wt).is_none());
        assert!(single_argv(&Launcher::Tmux { bin: tmux.into(), pane: None }, script, "", wt).is_none());
        assert_eq!(
            herdr_create_argv(&herdr, wt, "agent w#1"),
            ["/b/herdr", "tab", "create", "--workspace", "w1", "--cwd", "/r/wt", "--label", "agent w#1", "--focus"]
        );
        let herdr = Launcher::Herdr { bin: "/b/herdr".into(), workspace: None };
        assert_eq!(herdr_create_argv(&herdr, wt, "l")[3], "--cwd");
    }

    /// tmux, for real, where it is installed: a server of its own (`-L`, through a wrapper as the launcher's program),
    /// a session, and the launcher from its pane, as `$TMUX_PANE` gives it: the window opens after the pane's, in the
    /// worktree, named, and runs the script.
    #[test]
    fn tmux_opens_a_window_on_a_real_server() {
        let Some(real) = which("tmux", std::env::var_os("PATH").as_deref()) else {
            eprintln!("no tmux: skipped");
            return;
        };
        let dir = bins("tmux-real", &[]).canonicalize().unwrap();
        let socket = format!("ghpr-tab-{}", std::process::id());
        let wrapper = dir.join("tmux");
        std::fs::write(&wrapper, format!("#!/bin/sh\nexec '{}' -L '{socket}' \"$@\"\n", real.display())).unwrap();
        std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755)).unwrap();
        let tmux = |args: &[&str]| {
            let out = Command::new(&wrapper).args(args).stdin(Stdio::null()).output().unwrap();
            assert!(out.status.success(), "tmux {args:?}: {}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        };
        tmux(&["-f", "/dev/null", "new-session", "-d", "-s", "dash", "-x", "80", "-y", "20"]);
        let pane = tmux(&["display-message", "-p", "-t", "dash", "#{pane_id}"]);
        let out = dir.join("out");
        let program = Program {
            argv: vec!["sh".into(), "-c".into(), format!("pwd -P >'{}'; sleep 5", out.display())],
            cwd: Some(dir.clone()),
            ..Program::default()
        };
        let req = TabRequest {
            launcher: Launcher::Tmux { bin: wrapper.clone(), pane: Some(pane) },
            program,
            label: "agent w#1".into(),
            worktree: dir.clone(),
            key: "github.com/a/w#1".into(),
            what: "the agent".into(),
        };
        // The script in a relative folder (as with TMPDIR=tmp-relative): the tab, in the worktree, still finds it.
        let relative = PathBuf::from(format!("target/gh-pr-review-dash-tab-relative-{}", std::process::id()));
        std::fs::create_dir_all(&relative).unwrap();
        let opened = open_in(&req, &relative);
        let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
        while opened.is_ok() && !out.exists() && std::time::Instant::now() < until {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let windows = tmux(&["list-windows", "-t", "dash", "-F", "#{window_index} #{window_name}"]);
        let _ = Command::new(&wrapper).arg("kill-server").output();
        opened.unwrap();
        assert_eq!(windows.lines().nth(1).map(|l| l.split_once(' ').unwrap().1), Some("agent w#1"), "{windows}");
        std::thread::sleep(std::time::Duration::from_millis(50));
        assert_eq!(std::fs::read_to_string(&out).unwrap().trim(), dir.display().to_string());
        assert_eq!(std::fs::read_dir(&relative).unwrap().count(), 0, "the script removed itself");
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::remove_dir_all(relative);
    }

    /// iTerm2's AppleScript compiles (compiled only: no window opens), on a Mac where iTerm2 is installed.
    #[test]
    fn the_iterm2_script_compiles() {
        let path = std::env::var_os("PATH");
        let (Some(osacompile), true) =
            (which("osacompile", path.as_deref()), Path::new("/Applications/iTerm.app").is_dir())
        else {
            eprintln!("no osacompile or iTerm2: skipped");
            return;
        };
        let dir = bins("iterm", &[]);
        let mut cmd = Command::new(osacompile);
        cmd.arg("-o").arg(dir.join("s.scpt"));
        for line in ITERM_SCRIPT {
            cmd.args(["-e", line]);
        }
        let out = cmd.stdin(Stdio::null()).output().unwrap();
        let _ = std::fs::remove_dir_all(dir);
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    }

    /// What the script can't hold: a folder or a PATH that is not UTF-8 (valid on Unix).
    #[test]
    fn a_folder_or_path_that_is_not_utf8() {
        use std::os::unix::ffi::OsStrExt;
        let bad = OsStr::from_bytes(b"/tmp/caf\xe9");
        assert_eq!(script_folder(Ok("/tmp/café".into())).unwrap(), PathBuf::from("/tmp/café"));
        assert_eq!(script_folder(Ok(bad.into())).unwrap_err(), "the dashboard's folder is not UTF-8");
        let gone = std::io::Error::new(std::io::ErrorKind::NotFound, "gone");
        assert_eq!(script_folder(Err(gone)).unwrap_err(), "the dashboard's folder: gone");
        assert_eq!(script_path_var(None).unwrap(), None);
        assert_eq!(script_path_var(Some(OsStr::new("/bin:/usr/bin"))).unwrap().as_deref(), Some("/bin:/usr/bin"));
        assert_eq!(script_path_var(Some(bad)).unwrap_err(), "the dashboard's PATH is not UTF-8");
    }

    #[test]
    fn herdrs_answer() {
        let answer = r#"{"id":"1","result":{"tab":{"tab_id":"w1:t4"},"root_pane":{"pane_id":"w1:p9","cwd":"/r"}}}"#;
        assert_eq!(herdr_pane(answer).unwrap(), "w1:p9");
        assert_eq!(herdr_pane("{}").unwrap_err(), "herdr tab create answered no pane: {}");
        assert!(herdr_pane("not json").is_err());
    }

    /// The script, run: it removes itself, goes to the folder, sets the environment, runs the program (quoted), and
    /// passes its status on; a program that did not start makes it wait for Enter (here: stdin at its end).
    #[test]
    fn the_script_runs_the_program() {
        let dir = bins("script", &[]);
        let out = dir.join("out it's");
        let program = Program {
            argv: vec![
                "sh".into(),
                "-c".into(),
                "printf '%s|%s|%s' \"$1\" \"$GH_X\" \"$(pwd -P)\" >\"$2\"; exit 4".into(),
                "sh".into(),
                "a 'b' $c".into(),
                out.display().to_string(),
            ],
            cwd: Some(dir.clone()),
            env: vec![("GH_X".into(), "it's $HOME `x`".into())],
            ..Program::default()
        };
        let text = script(&program, "the agent");
        let path = dir.join("script");
        std::fs::write(&path, &text).unwrap();
        let status = Command::new("sh").arg(&path).stdin(Stdio::null()).status().unwrap();
        assert_eq!(status.code(), Some(4));
        assert!(!path.exists(), "it removes itself");
        let real = dir.canonicalize().unwrap();
        assert_eq!(std::fs::read_to_string(&out).unwrap(), format!("a 'b' $c|it's $HOME `x`|{}", real.display()));

        let program = Program { argv: vec!["/no/such/agent".into()], ..Program::default() };
        std::fs::write(&path, script(&program, "the agent")).unwrap();
        let out = Command::new("sh").arg(&path).stdin(Stdio::null()).output().unwrap();
        assert_eq!(out.status.code(), Some(127));
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(stderr.contains("the agent did not start (exit 127). Press Enter to close."), "{stderr}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_missing_script_folder_waits_for_enter() {
        use std::io::{BufRead, BufReader};

        let dir = bins("script-cd", &[]);
        let path = dir.join("script");
        let program =
            Program { cwd: Some(dir.join("missing folder")), argv: vec!["true".into()], ..Program::default() };
        std::fs::write(&path, script(&program, "the agent")).unwrap();
        let mut child = Command::new("sh").arg(&path).stdin(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        let mut stderr = BufReader::new(child.stderr.take().unwrap());
        let mut line = String::new();
        let mut diagnostic = String::new();
        while stderr.read_line(&mut line).unwrap() != 0 {
            diagnostic.push_str(&line);
            if line.contains("Press Enter to close.") {
                break;
            }
            line.clear();
        }
        assert!(diagnostic.contains("missing folder"), "{diagnostic}");
        assert!(line.contains("the agent did not start (exit "), "{diagnostic}");
        assert!(child.try_wait().unwrap().is_none(), "the tab must stay open until Enter");
        child.stdin.as_mut().unwrap().write_all(b"\n").unwrap();
        let status = child.wait().unwrap().code().unwrap();
        assert_ne!(status, 0);
        assert!(line.contains(&format!("(exit {status}).")), "{diagnostic}");
        assert!(!path.exists(), "the script removes itself");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_failure_says_why() {
        let err = run(
            &[
                "sh".into(),
                "-c".into(),
                r#"echo '{"error":{"code":"x","message":"no such workspace"}}' >&2; exit 1"#.into(),
            ],
            &[],
        )
        .unwrap_err();
        assert_eq!(err, "sh exited with code 1: no such workspace");
        let err = run(&["sh".into(), "-c".into(), "echo 'plain\nmore' >&2; exit 2".into()], &[]).unwrap_err();
        assert_eq!(err, "sh exited with code 2: plain");
        assert_eq!(run(&["sh".into(), "-c".into(), "exit 3".into()], &[]).unwrap_err(), "sh exited with code 3");
        assert!(run(&["/no/such/program".into()], &[]).unwrap_err().starts_with("cannot run program: "));
    }
}
