//! The `dash` section of `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`.
//!
//! Everything has a default and a missing file is fine. Keys the dashboard does not know yet
//! (`launcher`, …) are ignored, so one config serves every version.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(default)]
pub struct Config {
    pub refresh_minutes: f64,
    /// Jobs running at once; more wait in a queue.
    pub max_jobs: usize,
    /// What a job's end does on top of the toast.
    pub notify: Notify,
    /// `--model` for jobs; `None`: the CLI's default (`GH_PR_REVIEW_MODEL`, else its own).
    pub model: Option<String>,
    pub theme: ThemeConfig,
    pub keys: BTreeMap<String, KeySpec>,
    /// `a`: the agent's command line.
    pub agent: AgentConfig,
    /// Where `a`'s agent runs: a new tab of the terminal the dashboard runs in, or that terminal (`tab.rs`).
    pub launcher: LauncherConfig,
    /// Polls GitHub's notifications (`gh pr-review poll`, as often as GitHub allows: a 304 costs nothing) and reads the
    /// status again when one comes, between the refreshes of `refresh_minutes`.
    pub watch_notifications: bool,
    /// The mouse in the lane view (`:mouse off` for the session); `false`: the terminal's in both views.
    pub mouse: bool,
}

/// `dash.agent`: `command` runs in the review worktree, through `sh -c`, with `{brief}`, `{worktree}`, `{pr}`, `{url}`
/// and `{number}` replaced by references to environment variables that hold their values (`actions::substitute`).
#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(default)]
pub struct AgentConfig {
    pub command: String,
}

impl Default for AgentConfig {
    fn default() -> Self {
        AgentConfig { command: crate::actions::DEFAULT_AGENT.into() }
    }
}

/// `dash.launcher` (the design's phase D5): where `a`'s agent runs. Jobs stay background processes: `job`, the
/// design's template for them, is not read yet.
#[derive(Debug, Clone, Deserialize, PartialEq, Default)]
#[serde(default)]
pub struct LauncherConfig {
    #[serde(rename = "type")]
    pub kind: LauncherType,
    /// `command`'s template for the agent: a command line, for `sh -c`, that opens a tab running `{cmd}`, with
    /// `{cwd}`, `{title}` and the agent's placeholders (`tab::LAUNCHER_PLACEHOLDERS`). `auto` takes it before the
    /// terminals it knows.
    pub agent: Option<String>,
}

/// `dash.launcher.type`. `auto`: a new tab when the terminal the dashboard runs in can open one (`launcher.agent`,
/// herdr, tmux, WezTerm, iTerm2, the first there), else the dashboard's terminal; `inline`: the dashboard's terminal;
/// `command`: `launcher.agent` (none: the dashboard's terminal); a terminal's name: that one, or an error saying why it
/// can't.
#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum LauncherType {
    #[default]
    Auto,
    Inline,
    Herdr,
    Tmux,
    Wezterm,
    Iterm2,
    Command,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            refresh_minutes: 5.0,
            max_jobs: 3,
            notify: Notify::Toast,
            model: None,
            theme: ThemeConfig::default(),
            keys: BTreeMap::new(),
            agent: AgentConfig::default(),
            launcher: LauncherConfig::default(),
            watch_notifications: true,
            mouse: true,
        }
    }
}

/// `dash.notify`: a job's end always shows a toast; `bell` rings the terminal bell too, `desktop` sends a desktop
/// notification through OSC 9 (for terminals that support it).
#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum Notify {
    #[default]
    Toast,
    Bell,
    Desktop,
}

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(default)]
pub struct ThemeConfig {
    pub mode: ThemeMode,
    pub accent: String,
}

impl Default for ThemeConfig {
    fn default() -> Self {
        ThemeConfig { mode: ThemeMode::Auto, accent: "cyan".into() }
    }
}

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum ThemeMode {
    #[default]
    Auto,
    Dark,
    Light,
}

impl ThemeMode {
    pub fn parse(s: &str) -> Option<ThemeMode> {
        match s {
            "auto" => Some(ThemeMode::Auto),
            "dark" => Some(ThemeMode::Dark),
            "light" => Some(ThemeMode::Light),
            _ => None,
        }
    }
}

/// One key (`"r"`) or several (`["j", "down"]`) for an action.
#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum KeySpec {
    One(String),
    Many(Vec<String>),
}

impl KeySpec {
    pub fn keys(&self) -> Vec<&str> {
        match self {
            KeySpec::One(k) => vec![k.as_str()],
            KeySpec::Many(ks) => ks.iter().map(String::as_str).collect(),
        }
    }
}

/// `${XDG_CONFIG_HOME:-~/.config}/gh-pr-review/config.json`.
pub fn config_path() -> Option<PathBuf> {
    let base = match std::env::var_os("XDG_CONFIG_HOME") {
        Some(x) if !x.is_empty() => PathBuf::from(x),
        _ => PathBuf::from(std::env::var_os("HOME")?).join(".config"),
    };
    Some(base.join("gh-pr-review").join("config.json"))
}

/// A model ID as `m` takes it for `dash.model`: `<provider>/<model>`, the provider without `/` or whitespace, the model
/// not empty and without whitespace (it may hold `/`: `openrouter/anthropic/claude`). Not starting with `-`, which the
/// CLI would read as an option. A loaded `dash.model` need not match (`parse`): one saved before is warned about.
pub fn valid_model(id: &str) -> bool {
    let Some((provider, model)) = id.split_once('/') else { return false };
    let plain = |s: &str| !s.is_empty() && !s.chars().any(char::is_whitespace);
    plain(provider) && plain(model) && !provider.starts_with('-')
}

/// What `save_model` did to the file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelEdit {
    Set,
    Removed,
    /// `dash.model` was that already (or unset, for a removal): nothing written.
    Unchanged,
}

/// Sets `dash.model` in the config file `path` to `model`, or removes it (`None`: rounds use the CLI's default). Only
/// that value changes, as `config_edit` edits the file: `dash` is made when missing; a removal takes the `model` member
/// only, and leaves `dash`, empty or not. A file that is not one JSON object, or whose `dash` is not an object (`null`
/// neither), is refused and left as it is. For a worker: it takes the file's lock.
pub fn save_model(path: &Path, model: Option<&str>) -> Result<ModelEdit, String> {
    use crate::config_edit::{lock, member, read, remove_member, root, set_member, string, target, write};
    let target = target(path)?;
    let _lock = lock(path, &target)?;
    let text = match (read(path, &target)?, model) {
        (None, None) => return Ok(ModelEdit::Unchanged),
        (None, Some(m)) => format!("{{\n  \"dash\": {{\n    \"model\": {}\n  }}\n}}\n", string(m)),
        (Some((text, obj)), model) => {
            let dash = match obj.get("dash") {
                None => None,
                Some(serde_json::Value::Object(dash)) => Some(dash),
                Some(_) => {
                    return Err(format!("the dash of {} is not an object: it was left as it is", path.display()));
                }
            };
            let current = dash.and_then(|d| d.get("model"));
            match (dash, model) {
                (_, Some(m)) if current.and_then(|c| c.as_str()) == Some(m) => return Ok(ModelEdit::Unchanged),
                (_, None) if current.is_none() => return Ok(ModelEdit::Unchanged),
                (None, Some(m)) => set_member(&text, root(&text), "dash", &format!("{{\"model\": {}}}", string(m)))?,
                (Some(_), model) => {
                    let (open, _) = member(&text, root(&text), "dash")?.ok_or("no dash in the file")?;
                    match model {
                        Some(m) => set_member(&text, open, "model", &string(m))?,
                        None => remove_member(&text, open, "model")?,
                    }
                }
                (None, None) => return Ok(ModelEdit::Unchanged),
            }
        }
    };
    // What the edit made must read back: never write a file the next read refuses.
    serde_json::from_str::<serde_json::Value>(&text).map_err(|e| format!("could not edit {}: {e}", path.display()))?;
    write(path, &target, &text)?;
    Ok(if model.is_some() { ModelEdit::Set } else { ModelEdit::Removed })
}

/// Parses the whole shared config file and returns its `dash` section.
pub fn parse(text: &str) -> Result<Config, String> {
    let root: serde_json::Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
    match root.get("dash") {
        None | Some(serde_json::Value::Null) => Ok(Config::default()),
        Some(dash) => {
            let cfg: Config = serde_json::from_value(dash.clone()).map_err(|e| format!("dash: {e}"))?;
            if cfg.refresh_minutes.is_nan() || cfg.refresh_minutes <= 0.0 {
                return Err("dash.refresh_minutes must be a positive number".into());
            }
            if cfg.max_jobs == 0 {
                return Err("dash.max_jobs must be 1 or more".into());
            }
            // As it always was: a model ID, which the CLI would not read as an option. `<provider>/<model>` is for
            // new input (`m`): a bare ID saved before keeps working, and the start says it (`App::start`).
            if cfg.model.as_deref().is_some_and(|m| m.trim().is_empty() || m.starts_with('-')) {
                return Err("dash.model must be a model ID".into());
            }
            if cfg.agent.command.trim().is_empty() {
                return Err("dash.agent.command must be a command line".into());
            }
            crate::actions::substitute(&cfg.agent.command, &crate::actions::PLACEHOLDERS)
                .map_err(|e| format!("dash.agent.command: {e}"))?;
            if let Some(t) = &cfg.launcher.agent {
                if t.trim().is_empty() {
                    return Err("dash.launcher.agent must be a command line".into());
                }
                let (_, used) = crate::actions::substitute_used(t, &crate::tab::LAUNCHER_PLACEHOLDERS)
                    .map_err(|e| format!("dash.launcher.agent: {e}"))?;
                // Where the shell reads it: not in a comment.
                if !used.contains(&"cmd") {
                    return Err("dash.launcher.agent must run {cmd} in the new tab".into());
                }
            }
            Ok(cfg)
        }
    }
}

/// Loads the config from `path`. A missing file gives the defaults; a bad one gives the
/// defaults and a warning.
pub fn load(path: Option<&Path>) -> (Config, Option<String>) {
    let Some(path) = path else {
        return (Config::default(), None);
    };
    match std::fs::read_to_string(path) {
        Ok(text) => match parse(&text) {
            Ok(cfg) => (cfg, None),
            Err(e) => (Config::default(), Some(format!("config {}: {e}; using defaults", path.display()))),
        },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (Config::default(), None),
        Err(e) => (Config::default(), Some(format!("config {}: {e}; using defaults", path.display()))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_dash_section_gives_defaults() {
        assert_eq!(parse(r#"{"stale_days": 30}"#).unwrap(), Config::default());
    }

    #[test]
    fn reads_the_dash_section_and_ignores_later_keys() {
        let cfg = parse(
            r#"{"dash": {"refresh_minutes": 2, "max_jobs": 2, "notify": "bell", "model": "m/x", "agent": {"command": "pi"},
                "launcher": {"type": "inline"},
                "theme": {"mode": "light", "accent": "magenta"},
                "keys": {"move_down": ["j", "n"], "run_round": "r"}}}"#,
        )
        .unwrap();
        assert_eq!(cfg.refresh_minutes, 2.0);
        assert_eq!((cfg.max_jobs, cfg.notify, cfg.model.as_deref()), (2, Notify::Bell, Some("m/x")));
        assert_eq!(cfg.theme.mode, ThemeMode::Light);
        assert_eq!(cfg.theme.accent, "magenta");
        assert_eq!(cfg.keys["move_down"].keys(), vec!["j", "n"]);
        assert_eq!(cfg.agent.command, "pi");
        assert!(cfg.watch_notifications, "on unless turned off");
        let cfg = parse(r#"{"dash": {}}"#).unwrap();
        assert_eq!((cfg.max_jobs, cfg.notify, cfg.model), (3, Notify::Toast, None));
        assert!(!parse(r#"{"dash": {"watch_notifications": false}}"#).unwrap().watch_notifications);
        assert!(cfg.mouse, "on unless turned off");
        assert!(!parse(r#"{"dash": {"mouse": false}}"#).unwrap().mouse);
        assert_eq!(cfg.agent.command, crate::actions::DEFAULT_AGENT);
        assert!(cfg.agent.command.starts_with("pi --no-context-files --no-skills --no-extensions "));
    }

    #[test]
    fn bad_values_are_errors() {
        assert!(parse(r#"{"dash": {"theme": {"mode": "sepia"}}}"#).is_err());
        assert!(parse(r#"{"dash": {"refresh_minutes": 0}}"#).is_err());
        assert!(parse(r#"{"dash": {"max_jobs": 0}}"#).is_err());
        assert!(parse(r#"{"dash": {"notify": "email"}}"#).is_err());
        assert!(parse(r#"{"dash": {"watch_notifications": "yes"}}"#).is_err());
        assert!(parse(r#"{"dash": {"model": "--no-post"}}"#).is_err());
        // On load, dash.model is a model ID as it always was: not empty, no leading `-`. The `<provider>/<model>`
        // pattern is for new input (`m`), so a saved bare ID keeps working, and so does the rest of the config.
        for bad in ["", " ", "-x/y", "--no-post"] {
            let err = parse(&format!(r#"{{"dash": {{"model": {}}}}}"#, serde_json::Value::from(bad))).unwrap_err();
            assert_eq!(err, "dash.model must be a model ID", "{bad:?}");
        }
        for good in ["github-copilot/gpt-5.6-sol", "openrouter/anthropic/claude-sonnet-5", "a/b", "gpt-5", "a/b c"] {
            let text = format!(r#"{{"dash": {{"model": {}}}}}"#, serde_json::Value::from(good));
            assert_eq!(parse(&text).unwrap().model.as_deref(), Some(good));
        }
        assert!(parse(r#"{"dash": {"agent": {"command": " "}}}"#).is_err());
        assert!(parse(r#"{"dash": {"agent": "pi"}}"#).is_err());
        // A placeholder in single quotes would not expand: a config error, which says so.
        let err = parse(r#"{"dash": {"agent": {"command": "pi 'Read {brief}'"}}}"#).unwrap_err();
        assert!(err.starts_with("dash.agent.command: {brief} is inside single quotes"), "{err}");
        assert!(parse("{").is_err());
    }

    /// `dash.launcher`: `auto` and no template by default; the design's `inline` and `command` (a `job` template is
    /// not read yet, and needs no `agent` one); an agent template must run `{cmd}`, its placeholders where the shell
    /// expands them.
    #[test]
    fn where_the_agent_opens() {
        let cfg = parse(r#"{"dash": {}}"#).unwrap();
        assert_eq!(cfg.launcher, LauncherConfig { kind: LauncherType::Auto, agent: None });
        for (name, kind) in [
            ("inline", LauncherType::Inline),
            ("herdr", LauncherType::Herdr),
            ("tmux", LauncherType::Tmux),
            ("wezterm", LauncherType::Wezterm),
            ("iterm2", LauncherType::Iterm2),
            ("command", LauncherType::Command),
        ] {
            let cfg = parse(&format!(r#"{{"dash": {{"launcher": {{"type": "{name}"}}}}}}"#)).unwrap();
            assert_eq!(cfg.launcher.kind, kind);
        }
        assert!(parse(r#"{"dash": {"launcher": {"type": "kitty"}}}"#).is_err());
        // The design's example.
        let cfg = parse(
            r#"{"dash": {"launcher": {"type": "command", "job": "tmux new-window -d -c {cwd} -n {title} {cmd}",
                "agent": "tmux new-window -c {cwd} -n {title} {cmd}"}}}"#,
        )
        .unwrap();
        assert_eq!(cfg.launcher.agent.as_deref(), Some("tmux new-window -c {cwd} -n {title} {cmd}"));
        assert_eq!(
            parse(r#"{"dash": {"launcher": {"agent": "mux new-tab {cwd}"}}}"#).unwrap_err(),
            "dash.launcher.agent must run {cmd} in the new tab"
        );
        assert_eq!(
            parse(r#"{"dash": {"launcher": {"agent": " "}}}"#).unwrap_err(),
            "dash.launcher.agent must be a command line"
        );
        let err = parse(r#"{"dash": {"launcher": {"agent": "mux '{cmd}'"}}}"#).unwrap_err();
        assert!(err.starts_with("dash.launcher.agent: {cmd} is inside single quotes"), "{err}");
        assert!(parse(r#"{"dash": {"launcher": {"agent": "mux {cmd} {brief} {pr}"}}}"#).is_ok());
        // {cmd} in a comment: the shell would not run it.
        assert_eq!(
            parse(r#"{"dash": {"launcher": {"agent": "tmux new-window # {cmd}"}}}"#).unwrap_err(),
            "dash.launcher.agent must run {cmd} in the new tab"
        );
    }

    /// A bare model ID saved before the pattern (`gpt-5`): the config keeps it and all its other settings.
    #[test]
    fn a_bare_model_id_keeps_the_config() {
        let cfg =
            parse(r#"{"dash": {"max_jobs": 1, "model": "gpt-5", "agent": {"command": "my-agent {brief}"}}}"#).unwrap();
        assert_eq!((cfg.max_jobs, cfg.model.as_deref()), (1, Some("gpt-5")));
        assert_eq!(cfg.agent.command, "my-agent {brief}");
        assert!(!valid_model("gpt-5"), "not new input");
    }

    struct Dir(PathBuf);

    impl Dir {
        fn new(name: &str) -> Dir {
            let d = std::env::temp_dir().join(format!("gh-pr-review-dash-model-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            Dir(d)
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn mode(p: &Path) -> u32 {
        use std::os::unix::fs::PermissionsExt;
        std::fs::metadata(p).unwrap().permissions().mode() & 0o777
    }

    /// No file: `dash.model` makes one, 0600, with the folder; a removal makes nothing.
    #[test]
    fn save_model_makes_the_file() {
        let d = Dir::new("new");
        let path = d.0.join("gh-pr-review").join("config.json");
        assert_eq!(save_model(&path, None).unwrap(), ModelEdit::Unchanged);
        assert!(!path.exists());
        assert_eq!(save_model(&path, Some("a/b")).unwrap(), ModelEdit::Set);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\n  \"dash\": {\n    \"model\": \"a/b\"\n  }\n}\n");
        assert_eq!(mode(&path), 0o600);
        assert_eq!(load(Some(&path)).0.model.as_deref(), Some("a/b"));
    }

    /// Only `dash.model` changes: the rest of the text stays, byte for byte; `dash` is made when missing, and stays,
    /// empty, when the model goes.
    #[test]
    fn save_model_changes_only_the_model() {
        let d = Dir::new("edit");
        let path = d.0.join("config.json");
        let before = "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"o/r\"]\n}\n";
        std::fs::write(&path, before).unwrap();
        std::fs::set_permissions(&path, std::os::unix::fs::PermissionsExt::from_mode(0o644)).unwrap();
        assert_eq!(save_model(&path, Some("github-copilot/claude-sonnet-5")).unwrap(), ModelEdit::Set);
        let with_dash = "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"o/r\"],\n    \"dash\": {\"model\": \"github-copilot/claude-sonnet-5\"}\n}\n";
        assert_eq!(std::fs::read_to_string(&path).unwrap(), with_dash);
        assert_eq!(mode(&path), 0o644, "the file keeps its mode");
        assert_eq!(save_model(&path, Some("github-copilot/claude-sonnet-5")).unwrap(), ModelEdit::Unchanged);
        assert_eq!(save_model(&path, None).unwrap(), ModelEdit::Removed);
        let empty_dash = "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"o/r\"],\n    \"dash\": {}\n}\n";
        assert_eq!(std::fs::read_to_string(&path).unwrap(), empty_dash);
        assert_eq!(save_model(&path, None).unwrap(), ModelEdit::Unchanged);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), empty_dash);

        let before = "{\n  \"dash\": {\n    \"max_jobs\": 2,\n    \"model\": \"x/y\",\n    \"theme\": {\"mode\": \"dark\"}\n  },\n  \"stale_days\": 30\n}\n";
        std::fs::write(&path, before).unwrap();
        assert_eq!(save_model(&path, Some("openrouter/anthropic/claude")).unwrap(), ModelEdit::Set);
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            before.replace("\"x/y\"", "\"openrouter/anthropic/claude\"")
        );
        assert_eq!(save_model(&path, None).unwrap(), ModelEdit::Removed);
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            "{\n  \"dash\": {\n    \"max_jobs\": 2,\n    \"theme\": {\"mode\": \"dark\"}\n  },\n  \"stale_days\": 30\n}\n"
        );
        let cfg = load(Some(&path)).0;
        assert_eq!((cfg.model, cfg.max_jobs), (None, 2));
        let mut names: Vec<String> =
            std::fs::read_dir(&d.0).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        assert_eq!(names, [".config.json.lock", "config.json"], "no temporary file left; the lock stays");
    }

    /// A file it can't read as one object with an object `dash` is refused, and never written; so is a symlink whose
    /// target is missing. Through a symlink, the file it points at changes.
    #[test]
    fn save_model_refuses_what_it_cannot_read() {
        let d = Dir::new("refuse");
        let path = d.0.join("config.json");
        for bad in
            ["{", "[1]", "", "{\"dash\": null}", "{\"dash\": 1}", "{\"dash\": [\"model\"]}", "{\"dash\": \"a/b\"}"]
        {
            std::fs::write(&path, bad).unwrap();
            assert!(save_model(&path, Some("a/b")).is_err(), "{bad}");
            assert!(save_model(&path, None).is_err(), "{bad}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), bad);
        }
        let err = save_model(&path, Some("a/b")).unwrap_err();
        assert!(err.contains("the dash of") && err.contains("is not an object"), "{err}");

        let real = d.0.join("dotfiles.json");
        std::fs::write(&real, "{}").unwrap();
        let link = d.0.join("link.json");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert_eq!(save_model(&link, Some("a/b")).unwrap(), ModelEdit::Set);
        assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read_to_string(&real).unwrap(), "{\"dash\": {\"model\": \"a/b\"}}");

        let dangling = d.0.join("dangling.json");
        std::os::unix::fs::symlink(d.0.join("unmounted").join("config.json"), &dangling).unwrap();
        let err = save_model(&dangling, Some("a/b")).unwrap_err();
        assert!(err.contains("is a symlink whose target can't be resolved"), "{err}");
        assert!(std::fs::symlink_metadata(&dangling).unwrap().file_type().is_symlink());
        assert!(!d.0.join("unmounted").exists());
    }

    /// The model and the ignore list edited at once (two dashboards, or `m` and `x` in one): each edit happens under
    /// the lock beside the file, so neither is lost.
    #[test]
    fn save_model_and_the_ignore_list_lose_no_edit() {
        let d = Dir::new("writers");
        let path = d.0.join("config.json");
        std::fs::write(&path, "{\"roots\": [\"~/repos\"]}\n").unwrap();
        let (p1, p2) = (path.clone(), path.clone());
        let models = std::thread::spawn(move || {
            for i in 0..40 {
                assert_eq!(save_model(&p1, Some(&format!("p/m{i}"))).unwrap(), ModelEdit::Set);
            }
        });
        let ignores = std::thread::spawn(move || {
            for i in 0..40 {
                assert_eq!(crate::ignore::add(&p2, &format!("o/r#{i}")).unwrap(), crate::ignore::Edit::Added);
            }
        });
        models.join().unwrap();
        ignores.join().unwrap();
        assert_eq!(load(Some(&path)).0.model.as_deref(), Some("p/m39"));
        assert_eq!(crate::ignore::entries(&path).unwrap().len(), 40);
    }

    #[test]
    fn missing_file_is_fine() {
        let (cfg, warn) = load(Some(Path::new("/nonexistent/gh-pr-review/config.json")));
        assert_eq!(cfg, Config::default());
        assert!(warn.is_none());
    }
}
