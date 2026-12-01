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
            if cfg.model.as_deref().is_some_and(|m| m.trim().is_empty() || m.starts_with('-')) {
                return Err("dash.model must be a model ID".into());
            }
            if cfg.agent.command.trim().is_empty() {
                return Err("dash.agent.command must be a command line".into());
            }
            crate::actions::substitute(&cfg.agent.command, &crate::actions::PLACEHOLDERS)
                .map_err(|e| format!("dash.agent.command: {e}"))?;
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
        let cfg = parse(r#"{"dash": {}}"#).unwrap();
        assert_eq!((cfg.max_jobs, cfg.notify, cfg.model), (3, Notify::Toast, None));
        assert_eq!(cfg.agent.command, crate::actions::DEFAULT_AGENT);
        assert!(cfg.agent.command.starts_with("pi --no-context-files --no-skills --no-extensions "));
    }

    #[test]
    fn bad_values_are_errors() {
        assert!(parse(r#"{"dash": {"theme": {"mode": "sepia"}}}"#).is_err());
        assert!(parse(r#"{"dash": {"refresh_minutes": 0}}"#).is_err());
        assert!(parse(r#"{"dash": {"max_jobs": 0}}"#).is_err());
        assert!(parse(r#"{"dash": {"notify": "email"}}"#).is_err());
        assert!(parse(r#"{"dash": {"model": "--no-post"}}"#).is_err());
        assert!(parse(r#"{"dash": {"agent": {"command": " "}}}"#).is_err());
        assert!(parse(r#"{"dash": {"agent": "pi"}}"#).is_err());
        // A placeholder in single quotes would not expand: a config error, which says so.
        let err = parse(r#"{"dash": {"agent": {"command": "pi 'Read {brief}'"}}}"#).unwrap_err();
        assert!(err.starts_with("dash.agent.command: {brief} is inside single quotes"), "{err}");
        assert!(parse("{").is_err());
    }

    #[test]
    fn missing_file_is_fine() {
        let (cfg, warn) = load(Some(Path::new("/nonexistent/gh-pr-review/config.json")));
        assert_eq!(cfg, Config::default());
        assert!(warn.is_none());
    }
}
