//! The model the rounds run with, shown and edited: `dash.model` when it is set (the dashboard's default, which jobs get
//! as `--model`), else the CLI's own (`gh pr-review --default-model`, read once at start in a worker: no `--model`).
//!
//! `m` edits `dash.model` in a one-line input: `<provider>/<model>`, checked as it is typed; enter saves it, empty
//! removes it (the rounds then use the CLI's default), esc cancels. A worker writes the file (`config::save_model`),
//! not the key: the config takes the new value once it is saved. In the `r`/`p` dialog `m` works too, and the dialog's
//! command follows; a job queued or running keeps the command it was given.

use crate::app::{App, Effect, Mode};
use crate::config::{ModelEdit, valid_model};
use crate::jobs_app::{Dialog, DialogView};
use crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::path::PathBuf;

/// What a round's model comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModelSource {
    /// `dash.model`: jobs get it as `--model`.
    Dashboard,
    /// The CLI's: `GH_PR_REVIEW_MODEL`, else its built-in one.
    Cli,
}

impl ModelSource {
    pub fn title(self) -> &'static str {
        match self {
            ModelSource::Dashboard => "dashboard default",
            ModelSource::Cli => "gh pr-review default",
        }
    }
}

/// `m`'s save: `dash.model` set to `model`, or removed (`None`), in the config file `path`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelRequest {
    pub id: u64,
    pub path: PathBuf,
    pub model: Option<String>,
}

/// Runs a save: for the worker.
pub fn save_work(req: &ModelRequest) -> Result<ModelEdit, String> {
    crate::config::save_model(&req.path, req.model.as_deref())
}

/// What the input holds, as `enter` takes it: `None` for an empty one (remove `dash.model`), else the model, or why it
/// is not one.
pub fn input_model(input: &str) -> Option<Result<String, String>> {
    let m = input.trim();
    if m.is_empty() {
        return None;
    }
    Some(if valid_model(m) {
        Ok(m.to_string())
    } else {
        Err("not <provider>/<model>: a provider, /, a model, no spaces".into())
    })
}

impl App {
    /// The model the next round runs with, and where it comes from; `None`: the CLI's, not known (yet, or its
    /// `--default-model` failed).
    pub fn effective_model(&self) -> (Option<String>, ModelSource) {
        match &self.config.model {
            Some(m) => (Some(m.clone()), ModelSource::Dashboard),
            None => (self.cli_model.clone().and_then(Result::ok), ModelSource::Cli),
        }
    }

    /// `github-copilot/gpt-5.6-sol (gh pr-review default)`; `gh pr-review default` when the CLI's is not known.
    pub fn model_text(&self) -> String {
        match self.effective_model() {
            (Some(m), source) => format!("{m} ({})", source.title()),
            (None, source) => source.title().to_string(),
        }
    }

    /// The CLI's `--default-model` answered (at start): a failure is said on the message line, and the model shows as
    /// "gh pr-review default".
    pub fn default_model_read(&mut self, result: Result<String, String>) {
        if let Err(e) = &result {
            self.warn(format!("Could not read gh pr-review's default model: {e}"));
        }
        self.cli_model = Some(result);
    }

    /// Whether the dashboard quits now: once asked to (`q`), and not while the model is being saved, which would be
    /// lost (the worker that saves it is not waited for at exit), nor while a shepherd approve or reject is asked for
    /// or runs (the quit would stop it half-way: an issue opened, its comment not posted), nor while the PRs that
    /// `:mute-stale` mutes are being added to the ignore list (lost the same way), nor while a hold or a lane (`H`, `L`,
    /// `:lanes`) is being written. A save, a mute or a hold or lane edit that fails cancels the quit.
    pub fn quitting(&self) -> bool {
        self.should_quit
            && self.model_saving.is_none()
            && self.inbox.busy.is_none()
            && self.muting.is_none()
            && self.organizing.is_empty()
    }

    /// `m`: the input, with `dash.model` in it (empty when it is unset).
    pub(crate) fn open_model_input(&mut self) {
        if self.config_path.is_none() {
            self.warn("No config file (HOME is not set)");
            return;
        }
        if self.model_saving.is_some() {
            self.info(format!("Saving the model{}", self.theme.ellipsis()));
            return;
        }
        self.model_input = self.config.model.clone().unwrap_or_default();
        self.mode = Mode::Model;
    }

    /// The input's keys: type, backspace, ctrl+u clears, enter saves (a model that is not one stays in the input, said
    /// in red), esc cancels.
    pub(crate) fn model_key(&mut self, ev: KeyEvent) {
        let ctrl = ev.modifiers.contains(KeyModifiers::CONTROL);
        match ev.code {
            KeyCode::Esc => self.mode = Mode::Normal,
            KeyCode::Enter => match input_model(&self.model_input) {
                Some(Err(_)) => {}
                Some(Ok(m)) => self.save_model(Some(m)),
                None => self.save_model(None),
            },
            KeyCode::Char('u') if ctrl => self.model_input.clear(),
            KeyCode::Backspace => {
                self.model_input.pop();
            }
            KeyCode::Char(c) if !ctrl => self.model_input.push(c),
            _ => {}
        }
    }

    fn save_model(&mut self, model: Option<String>) {
        self.mode = Mode::Normal;
        let Some(path) = self.config_path.clone() else { return };
        let id = self.next_check_id;
        self.next_check_id += 1;
        self.model_saving = Some(id);
        self.info(format!("Saving the model{}", self.theme.ellipsis()));
        self.effects.push(Effect::SaveModel(ModelRequest { id, path, model }));
    }

    /// The worker saved the model, or could not: the config takes it once it is in the file. The `r`/`p` dialog shows
    /// the new model and its command, to be read again before Start.
    pub(crate) fn model_saved(&mut self, id: u64, model: Option<String>, result: Result<ModelEdit, String>) {
        if self.model_saving == Some(id) {
            self.model_saving = None;
        }
        let edit = match result {
            Ok(edit) => edit,
            Err(e) => {
                // A quit asked for meanwhile waits: the error is to be seen first.
                self.should_quit = false;
                self.warn(format!("Could not save the model: {e}"));
                return;
            }
        };
        self.config.model = model.clone();
        let cli = match &self.cli_model {
            Some(Ok(m)) => format!(" ({m})"),
            _ => String::new(),
        };
        self.info(match (edit, model) {
            (ModelEdit::Unchanged, Some(m)) => format!("The rounds' model is {m} already"),
            (_, Some(m)) => format!("Rounds run with {m} (dashboard default), saved as dash.model"),
            (ModelEdit::Unchanged, None) => format!("dash.model is not set: rounds use gh pr-review's default{cli}"),
            (_, None) => format!("Removed dash.model: rounds use gh pr-review's default{cli}"),
        });
        if matches!(self.dialog, Some(Dialog::Launch(_))) {
            self.dialog_view = DialogView::default();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::WorkerMsg;
    use crate::config::Config;
    use crate::jobs::{CheckAnswer, JobKind};
    use crate::jobs_app::Launch;
    use crate::keys::Keymap;
    use crate::theme::{Mode as ThemeMode, Theme};

    struct Dir(PathBuf);

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// An app whose config file is `config.json` in a folder of its own; the CLI's default model read.
    fn app(name: &str) -> (App, Dir) {
        let d = std::env::temp_dir().join(format!("gh-pr-review-dash-run-model-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        let mut app = App::new(Config::default(), Theme::new(ThemeMode::Dark, "cyan", true, false), Keymap::default());
        app.config_path = Some(d.join("config.json"));
        app.on_worker(WorkerMsg::DefaultModel(Ok("github-copilot/gpt-5.6-sol".into())));
        (app, Dir(d))
    }

    fn key(c: char) -> KeyEvent {
        KeyEvent::new(KeyCode::Char(c), KeyModifiers::NONE)
    }

    fn code(c: KeyCode) -> KeyEvent {
        KeyEvent::new(c, KeyModifiers::NONE)
    }

    fn typed(app: &mut App, s: &str) {
        for c in s.chars() {
            app.handle_key(key(c));
        }
    }

    /// The save the app asked for, run as the worker runs it, and its answer given back.
    fn run_save(app: &mut App) -> ModelRequest {
        let req = match app.effects.pop() {
            Some(Effect::SaveModel(req)) => req,
            other => panic!("{other:?}"),
        };
        let result = save_work(&req);
        app.on_worker(WorkerMsg::Model { id: req.id, model: req.model.clone(), result });
        req
    }

    fn message(app: &App) -> String {
        app.message.as_ref().map(|m| m.text.clone()).unwrap_or_default()
    }

    /// The model is `dash.model` when it is set, else the CLI's; unknown (being read, or its read failed), it is
    /// "gh pr-review default", and a failure is said.
    #[test]
    fn the_model_and_where_it_comes_from() {
        let (mut app, _d) = app("effective");
        assert_eq!(app.effective_model(), (Some("github-copilot/gpt-5.6-sol".into()), ModelSource::Cli));
        assert_eq!(app.model_text(), "github-copilot/gpt-5.6-sol (gh pr-review default)");
        app.config.model = Some("github-copilot/claude-sonnet-5".into());
        assert_eq!(app.model_text(), "github-copilot/claude-sonnet-5 (dashboard default)");
        let mut fresh = App::new(Config::default(), app.theme.clone(), Keymap::default());
        assert_eq!(fresh.model_text(), "gh pr-review default", "while it is read");
        fresh.start();
        assert!(fresh.effects.contains(&Effect::DefaultModel), "read at start");
        fresh.on_worker(WorkerMsg::DefaultModel(Err("--default-model: Unknown option".into())));
        assert_eq!(fresh.model_text(), "gh pr-review default");
        let m = fresh.message.as_ref().unwrap();
        assert!(m.error && m.text.contains("Unknown option"), "{}", m.text);
    }

    /// `m` opens the input with `dash.model` in it; a model that is not one stays there, with nothing saved; esc
    /// cancels.
    #[test]
    fn the_input_checks_the_model() {
        let (mut app, d) = app("input");
        app.handle_key(key('m'));
        assert_eq!((app.mode, app.model_input.as_str()), (Mode::Model, ""), "dash.model unset: empty");
        typed(&mut app, "gpt 5");
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, Mode::Model, "not a model: it stays");
        assert!(app.effects.is_empty());
        app.handle_key(code(KeyCode::Esc));
        assert_eq!(app.mode, Mode::Normal);
        assert!(app.effects.is_empty() && app.config.model.is_none());
        assert!(!d.0.join("config.json").exists());
        app.config.model = Some("a/b".into());
        app.handle_key(key('m'));
        assert_eq!(app.model_input, "a/b", "prefilled");
        app.handle_key(KeyEvent::new(KeyCode::Char('u'), KeyModifiers::CONTROL));
        assert_eq!(app.model_input, "");
    }

    /// enter saves the model in a worker; the config takes it once saved. Empty removes it: the CLI's default again.
    #[test]
    fn enter_saves_and_empty_removes() {
        let (mut app, d) = app("save");
        app.handle_key(key('m'));
        typed(&mut app, "github-copilot/claude-sonnet-5");
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, Mode::Normal);
        assert!(app.model_saving.is_some());
        assert!(app.config.model.is_none(), "not before it is saved");
        let req = run_save(&mut app);
        assert_eq!(req.model.as_deref(), Some("github-copilot/claude-sonnet-5"));
        assert_eq!(app.config.model.as_deref(), Some("github-copilot/claude-sonnet-5"));
        assert!(app.model_saving.is_none());
        assert!(message(&app).starts_with("Rounds run with github-copilot/claude-sonnet-5 (dashboard default)"));
        let path = d.0.join("config.json");
        assert_eq!(crate::config::load(Some(&path)).0.model.as_deref(), Some("github-copilot/claude-sonnet-5"));

        app.handle_key(key('m'));
        assert_eq!(app.model_input, "github-copilot/claude-sonnet-5");
        app.handle_key(KeyEvent::new(KeyCode::Char('u'), KeyModifiers::CONTROL));
        app.handle_key(code(KeyCode::Enter));
        let req = run_save(&mut app);
        assert_eq!(req.model, None);
        assert_eq!(app.config.model, None);
        assert_eq!(message(&app), "Removed dash.model: rounds use gh pr-review's default (github-copilot/gpt-5.6-sol)");
        assert_eq!(app.model_text(), "github-copilot/gpt-5.6-sol (gh pr-review default)");
        assert_eq!(crate::config::load(Some(&path)).0.model, None);
    }

    /// A save that fails keeps the model as it was, and says why.
    #[test]
    fn a_failed_save_changes_nothing() {
        let (mut app, d) = app("fail");
        std::fs::write(d.0.join("config.json"), "{").unwrap();
        app.handle_key(key('m'));
        typed(&mut app, "a/b");
        app.handle_key(code(KeyCode::Enter));
        run_save(&mut app);
        assert_eq!(app.config.model, None);
        let m = app.message.as_ref().unwrap();
        assert!(m.error && m.text.starts_with("Could not save the model: "), "{}", m.text);
        assert_eq!(std::fs::read_to_string(d.0.join("config.json")).unwrap(), "{");
    }

    /// enter, then `q` before the worker answers (one batch of events): the dashboard does not quit until the model is
    /// saved, then quits.
    #[test]
    fn q_right_after_enter_waits_for_the_save() {
        let (mut app, d) = app("quit");
        app.handle_key(key('m'));
        typed(&mut app, "a/b");
        app.handle_key(code(KeyCode::Enter));
        app.handle_key(key('q'));
        assert!(!app.quitting(), "not while the model is being saved");
        assert!(message(&app).starts_with("Saving the model"), "{}", message(&app));
        run_save(&mut app);
        assert!(app.quitting(), "saved: it quits");
        assert_eq!(crate::config::load(Some(&d.0.join("config.json"))).0.model.as_deref(), Some("a/b"));
    }

    /// The same, with a save that fails: no quit, and the error stays on the message line.
    #[test]
    fn q_right_after_a_failed_save_does_not_quit() {
        let (mut app, d) = app("quit-fail");
        std::fs::write(d.0.join("config.json"), "{").unwrap();
        app.handle_key(key('m'));
        typed(&mut app, "a/b");
        app.handle_key(code(KeyCode::Enter));
        app.handle_key(key('q'));
        assert!(!app.quitting());
        run_save(&mut app);
        assert!(!app.quitting() && !app.should_quit, "the error is to be seen");
        let m = app.message.as_ref().unwrap();
        assert!(m.error && m.text.starts_with("Could not save the model: "), "{}", m.text);
        // Control: q now quits.
        app.handle_key(key('q'));
        assert!(app.quitting());
    }

    /// `m` and `:model` work in the Jobs view and a job's log too: the input opens there, and esc goes back to the same
    /// view (the log still open).
    #[test]
    fn m_in_the_jobs_view_and_a_log() {
        use crate::app::View;
        use crate::jobs_app::LogView;
        let (mut app, _d) = app("jobs");
        for view in [View::Jobs, View::Log] {
            for palette in [false, true] {
                app.view = view;
                app.log = (view == View::Log).then(|| LogView { id: "j1".into(), ..LogView::default() });
                if palette {
                    app.handle_key(key(':'));
                    assert_eq!(app.mode, Mode::Palette, "{view:?}");
                    typed(&mut app, "model");
                    app.handle_key(code(KeyCode::Enter));
                } else {
                    app.handle_key(key('m'));
                }
                assert_eq!(app.mode, Mode::Model, "{view:?}, palette: {palette}");
                app.handle_key(code(KeyCode::Esc));
                assert_eq!((app.mode, app.view), (Mode::Normal, view));
                assert_eq!(app.log.as_ref().map(|l| l.id.as_str()), (view == View::Log).then_some("j1"));
            }
        }
    }

    /// In the `r`/`p` dialog, `m` changes the model: the dialog's command takes it once saved (and is to be read
    /// again before Start), and Start waits for the save.
    #[test]
    fn m_in_the_round_dialog() {
        let (mut app, _d) = app("dialog");
        app.jobs_ctx = None;
        let decision = serde_json::from_str(r#"{"next_round":2,"decision":"run"}"#).unwrap();
        let check = Ok(CheckAnswer { code: 0, decision, login: "me".into(), host: "github.com".into() });
        let launch = Launch {
            id: "test".into(),
            kind: JobKind::Round,
            key: "github.com/o/r#1".into(),
            url: "u".into(),
            check,
            selected: 0,
        };
        app.set_dialog(Some(Dialog::Launch(Box::new(launch))));
        let argv = |app: &App| match &app.dialog {
            Some(Dialog::Launch(l)) => app.launch_argv(l).join(" "),
            other => panic!("{other:?}"),
        };
        assert_eq!(argv(&app), "u -y -u me --no-merge-notice", "no --model for the CLI's default");
        app.dialog_view.seen_all = true;
        app.handle_key(key('m'));
        assert_eq!(app.mode, Mode::Model);
        assert!(app.dialog.is_some(), "the dialog stays under the input");
        typed(&mut app, "a/b");
        app.handle_key(code(KeyCode::Enter));
        // Start before the save is in: refused, the dialog stays.
        app.handle_key(key('y'));
        assert!(matches!(app.dialog, Some(Dialog::Launch(_))));
        assert!(message(&app).starts_with("Saving the model"), "{}", message(&app));
        run_save(&mut app);
        assert_eq!(argv(&app), "u -y -u me --model a/b --no-merge-notice");
        assert!(!app.dialog_view.seen_all, "the changed dialog is read again");
        // Removed: the command goes back to the CLI's default.
        app.handle_key(key('m'));
        app.handle_key(KeyEvent::new(KeyCode::Char('u'), KeyModifiers::CONTROL));
        app.handle_key(code(KeyCode::Enter));
        run_save(&mut app);
        assert_eq!(argv(&app), "u -y -u me --no-merge-notice");
        // A check that failed has no command: m does nothing there.
        app.set_dialog(Some(Dialog::Launch(Box::new(Launch {
            id: "test".into(),
            kind: JobKind::Round,
            key: "github.com/o/r#1".into(),
            url: "u".into(),
            check: Err("no".into()),
            selected: 0,
        }))));
        app.handle_key(key('m'));
        assert_eq!(app.mode, Mode::Normal);
    }

    /// A `dash.model` saved before the pattern (a bare ID) still runs the rounds, as `--model`; the start says once
    /// that it is not `<provider>/<model>`, and the input it fills shows it as not one until it is edited.
    #[test]
    fn a_bare_model_from_the_config() {
        let (mut app, _d) = app("bare");
        app.config.model = Some("gpt-5".into());
        app.start();
        let m = app.message.as_ref().expect("a warning");
        assert!(m.error);
        assert_eq!(m.text, "dash.model gpt-5 is not <provider>/<model>; m changes it");
        assert_eq!(app.model_text(), "gpt-5 (dashboard default)");
        let launch = Launch {
            id: "test".into(),
            kind: JobKind::Round,
            key: "github.com/o/r#1".into(),
            url: "u".into(),
            check: Err("no".into()),
            selected: 0,
        };
        assert_eq!(app.launch_argv(&launch).join(" "), "u -y --model gpt-5 --no-merge-notice", "passed as it is");
        app.message = None;
        app.handle_key(key('m'));
        assert_eq!((app.mode, app.model_input.as_str()), (Mode::Model, "gpt-5"));
        assert!(matches!(input_model(&app.model_input), Some(Err(_))), "shown as not a model");
        app.handle_key(code(KeyCode::Enter));
        assert_eq!(app.mode, Mode::Model, "not saved as it is");
        assert!(app.effects.iter().all(|e| !matches!(e, Effect::SaveModel(_))));
        app.handle_key(code(KeyCode::Esc));
        assert!(app.message.is_none(), "once: at start only");
    }

    /// Control: a `<provider>/<model>` from the config, or none, starts without a warning.
    #[test]
    fn a_valid_model_from_the_config_gives_no_warning() {
        for model in [Some("github-copilot/claude-sonnet-5"), None] {
            let (mut app, _d) = app("valid");
            app.config.model = model.map(String::from);
            app.start();
            assert!(app.message.is_none(), "{model:?}: {:?}", app.message.as_ref().map(|m| &m.text));
        }
    }

    #[test]
    fn the_input_is_a_model_or_empty() {
        assert_eq!(input_model("  "), None);
        assert_eq!(input_model(" github-copilot/claude-sonnet-5 "), Some(Ok("github-copilot/claude-sonnet-5".into())));
        assert_eq!(input_model("openrouter/anthropic/claude"), Some(Ok("openrouter/anthropic/claude".into())));
        for bad in ["gpt-5", "a /b", "/b", "a/", "-a/b"] {
            assert!(matches!(input_model(bad), Some(Err(_))), "{bad}");
        }
    }
}
