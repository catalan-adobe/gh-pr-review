//! `dash.watch_notifications`: the dashboard polls GitHub's notifications (`gh pr-review poll`) and reads the status
//! again when they change, between the refreshes of `dash.refresh_minutes`.
//!
//! The first poll goes with the first refresh, at start: it takes in each account's ETag. Each next one gives the last
//! answer's ETags (`--since`), as often as GitHub asks (`X-Poll-Interval`, 60 s), and GitHub answers 304, which costs
//! nothing, while nothing changed. A change (a review request, a mention, a review or comment on a PR of mine or a
//! thread I commented on) starts a refresh, or one more after the one running, and another a minute later: a PR that a
//! new review request makes mine is found by a search, which GitHub indexes a little later. A poll that fails waits
//! `dash.refresh_minutes` (a minute at least), said once until that changes or a poll succeeds: the periodic refresh
//! goes on as before.

use crate::app::{App, Effect};
use crate::model::Poll;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

/// The shortest wait between two polls, whatever an answer says.
pub const MIN_INTERVAL: Duration = Duration::from_secs(60);

/// How long after a change the follow-up refresh comes.
pub const FOLLOW_UP: Duration = Duration::from_secs(60);

/// A poll for the worker: its `id`, and the ETags of the last answer (empty: the first poll).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PollRequest {
    pub id: u64,
    pub since: BTreeMap<String, String>,
}

#[derive(Debug, Default)]
pub struct PollState {
    /// The last answer's ETags: the next poll's `--since`.
    pub etags: BTreeMap<String, String>,
    /// The poll whose answer is awaited: one at a time.
    pub in_flight: Option<u64>,
    next_id: u64,
    /// When the next poll is due; `None` while one runs, or before the first.
    pub next: Option<Instant>,
    /// When the follow-up refresh of the last change is due.
    pub follow_up: Option<Instant>,
    /// Nothing to poll (fixtures): no more polls.
    pub unavailable: bool,
    /// What the polls can't do, said once until it changes or a poll succeeds.
    pub failing: Option<String>,
}

impl App {
    /// Whether the dashboard polls GitHub's notifications: the CLI is there and `dash.watch_notifications` is on.
    pub fn watching(&self) -> bool {
        self.cli.is_some() && self.config.watch_notifications && !self.poll.unavailable
    }

    /// Asks for a poll, unless one runs or the dashboard does not watch.
    pub(crate) fn request_poll(&mut self) {
        if !self.watching() || self.poll.in_flight.is_some() {
            return;
        }
        self.poll.next_id += 1;
        let id = self.poll.next_id;
        self.poll.in_flight = Some(id);
        self.poll.next = None;
        self.effects.push(Effect::Poll(PollRequest { id, since: self.poll.etags.clone() }));
    }

    /// The poll and the follow-up refresh that are due.
    pub(crate) fn poll_tick(&mut self, now: Instant) {
        if self.poll.follow_up.is_some_and(|t| now >= t) {
            self.poll.follow_up = None;
            self.refresh_for_poll();
        }
        if self.poll.next.is_some_and(|t| now >= t) {
            self.request_poll();
        }
    }

    /// A refresh now, or one more after the one running: the one running may have read before the change.
    fn refresh_for_poll(&mut self) {
        if self.refreshing {
            self.refresh_again = true;
        } else {
            self.start_refresh();
        }
    }

    /// The answer to the poll `id`: only the one awaited counts.
    pub(crate) fn poll_answered(&mut self, id: u64, result: Result<Option<Poll>, String>, now: Instant) {
        if self.poll.in_flight != Some(id) {
            return;
        }
        self.poll.in_flight = None;
        let poll = match result {
            Ok(None) => {
                self.poll.unavailable = true;
                self.poll.next = None;
                return;
            }
            Ok(Some(poll)) => poll,
            Err(e) => return self.poll_failed(e, now),
        };
        let failed: Vec<String> = poll
            .accounts
            .iter()
            .filter(|a| !a.ok)
            .map(|a| {
                let who = a.user.as_deref().map_or_else(|| a.host.clone(), |u| format!("{u}@{}", a.host));
                format!("{who} ({})", a.error.as_deref().unwrap_or("failed"))
            })
            .collect();
        // The accounts it could not poll keep their ETags in the answer: the next poll asks them again.
        self.poll.etags = poll.etags;
        if !poll.accounts.is_empty() && failed.len() == poll.accounts.len() {
            return self.poll_failed(failed.join("; "), now);
        }
        if failed.is_empty() {
            self.poll.failing = None;
        } else {
            self.poll_failing(format!("Not watching the notifications of {}", failed.join("; ")));
        }
        let interval = Duration::from_secs(poll.interval.unwrap_or(0)).max(MIN_INTERVAL);
        self.poll.next = Some(now + interval);
        if poll.changed {
            self.refresh_for_poll();
            self.poll.follow_up = Some(now + FOLLOW_UP);
        }
    }

    /// A poll that failed: the next one waits `dash.refresh_minutes`, a minute at least.
    fn poll_failed(&mut self, error: String, now: Instant) {
        let minutes = self.config.refresh_minutes.max(0.1);
        self.poll.next = Some(now + Duration::from_secs_f64(minutes * 60.0).max(MIN_INTERVAL));
        self.poll_failing(format!(
            "Not watching GitHub notifications: {error}; the list refreshes every {minutes} min"
        ));
    }

    /// Says what the polls can't do: once, until it changes (another account fails, or all of them) or a poll succeeds.
    fn poll_failing(&mut self, text: String) {
        if self.poll.failing.as_deref() != Some(text.as_str()) {
            self.warn(text.clone());
            self.poll.failing = Some(text);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::app::WorkerMsg;
    use crate::config::Config;
    use crate::keys::Keymap;
    use crate::model::{Account, parse_poll};
    use crate::theme::{Mode as ThemeMode, Theme};

    fn app() -> App {
        let mut app = App::new(Config::default(), Theme::new(ThemeMode::Dark, "cyan", true, false), Keymap::default());
        app.cli = Some(vec!["gh".into(), "pr-review".into()]);
        app
    }

    fn polls(app: &App) -> Vec<PollRequest> {
        app.effects.iter().filter_map(|e| if let Effect::Poll(r) = e { Some(r.clone()) } else { None }).collect()
    }

    fn refreshes(app: &App) -> usize {
        app.effects.iter().filter(|e| matches!(e, Effect::Refresh)).count()
    }

    fn answer(changed: bool, interval: Option<u64>, etag: &str) -> Poll {
        let mut p = parse_poll(r#"{"schema":1}"#).unwrap();
        p.changed = changed;
        p.interval = interval;
        p.etags.insert("github.com me".into(), etag.into());
        p.accounts = vec![account("me", None)];
        p
    }

    fn account(user: &str, error: Option<&str>) -> Account {
        Account {
            host: "github.com".into(),
            user: Some(user.into()),
            ok: error.is_none(),
            error: error.map(Into::into),
        }
    }

    /// The app after start, its first refresh answered, and its first poll answered with `first`.
    fn started(first: Poll) -> (App, Instant) {
        let mut app = app();
        app.start();
        let id = polls(&app)[0].id;
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(Default::default()) });
        let now = Instant::now();
        app.effects.clear();
        app.poll_answered(id, Ok(Some(first)), now);
        (app, now)
    }

    #[test]
    fn the_first_poll_goes_with_the_first_refresh_and_gives_no_etags() {
        let mut app = app();
        app.start();
        assert_eq!(polls(&app), [PollRequest { id: 1, since: BTreeMap::new() }]);
        assert!(app.effects.iter().any(|e| matches!(e, Effect::LoadInitial)));
        // Fixtures (no CLI) or dash.watch_notifications off: no poll.
        let mut app = self::app();
        app.cli = None;
        app.start();
        assert!(polls(&app).is_empty());
        let mut app = self::app();
        app.config.watch_notifications = false;
        app.start();
        assert!(polls(&app).is_empty());
    }

    #[test]
    fn nothing_changed_waits_for_the_interval_then_polls_with_the_etags() {
        let (mut app, now) = started(answer(false, Some(60), "\"e0\""));
        assert_eq!(refreshes(&app), 0);
        app.poll_tick(now + Duration::from_secs(59));
        assert!(polls(&app).is_empty(), "not before GitHub's interval");
        app.poll_tick(now + Duration::from_secs(60));
        let since = BTreeMap::from([("github.com me".to_string(), "\"e0\"".to_string())]);
        assert_eq!(polls(&app), [PollRequest { id: 2, since }]);
        // One at a time: no other poll while it runs.
        app.poll_tick(now + Duration::from_secs(600));
        assert_eq!(polls(&app).len(), 1);
    }

    #[test]
    fn the_interval_is_githubs_but_never_under_a_minute() {
        let (mut app, now) = started(answer(false, Some(5), "\"e0\""));
        app.poll_tick(now + Duration::from_secs(59));
        assert!(polls(&app).is_empty());
        let (mut app, now) = started(answer(false, Some(120), "\"e0\""));
        app.poll_tick(now + Duration::from_secs(119));
        assert!(polls(&app).is_empty());
        app.poll_tick(now + Duration::from_secs(120));
        assert_eq!(polls(&app).len(), 1);
        // No interval in the answer: a minute.
        let (mut app, now) = started(answer(false, None, "\"e0\""));
        app.poll_tick(now + MIN_INTERVAL);
        assert_eq!(polls(&app).len(), 1);
    }

    #[test]
    fn a_change_refreshes_now_and_once_more_a_minute_later() {
        let (mut app, now) = started(answer(false, Some(60), "\"e0\""));
        app.poll_tick(now + Duration::from_secs(60));
        let id = polls(&app)[0].id;
        app.effects.clear();
        let then = now + Duration::from_secs(61);
        app.poll_answered(id, Ok(Some(answer(true, Some(60), "\"e1\""))), then);
        assert_eq!(refreshes(&app), 1, "a refresh now");
        assert!(app.refreshing);
        assert_eq!(app.poll.etags["github.com me"], "\"e1\"");
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(Default::default()) });
        app.effects.clear();
        app.poll_tick(then + FOLLOW_UP - Duration::from_secs(1));
        assert_eq!(refreshes(&app), 0);
        app.poll_tick(then + FOLLOW_UP);
        assert_eq!(refreshes(&app), 1, "the follow-up");
        app.effects.retain(|e| !matches!(e, Effect::Poll(_)));
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(Default::default()) });
        app.effects.clear();
        app.poll_tick(then + FOLLOW_UP * 3);
        assert_eq!(refreshes(&app), 0, "only one follow-up");
    }

    #[test]
    fn a_change_while_a_refresh_runs_asks_for_one_more_after_it() {
        let (mut app, now) = started(answer(false, Some(60), "\"e0\""));
        app.refresh();
        app.effects.clear();
        app.poll_tick(now + Duration::from_secs(60));
        let id = polls(&app)[0].id;
        app.poll_answered(id, Ok(Some(answer(true, Some(60), "\"e1\""))), now + Duration::from_secs(61));
        assert_eq!(refreshes(&app), 0, "not two at once");
        assert!(app.refresh_again);
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(Default::default()) });
        assert_eq!(refreshes(&app), 1, "the refresh after it");
    }

    #[test]
    fn an_answer_to_another_poll_is_not_taken() {
        let mut app = app();
        app.start();
        app.poll_answered(7, Ok(Some(answer(true, Some(60), "\"x\""))), Instant::now());
        assert!(app.poll.etags.is_empty());
        assert_eq!(app.poll.in_flight, Some(1));
    }

    #[test]
    fn a_failed_poll_waits_for_the_refresh_interval_and_says_so_once() {
        let mut app = app();
        app.config.refresh_minutes = 5.0;
        app.start();
        let now = Instant::now();
        app.poll_answered(1, Err("poll: exited with code 1: gh: down".into()), now);
        let said = app.message.as_ref().map(|m| m.text.clone()).unwrap();
        assert_eq!(
            said,
            "Not watching GitHub notifications: poll: exited with code 1: gh: down; the list refreshes every 5 min"
        );
        app.message = None;
        app.poll_tick(now + Duration::from_secs(299));
        assert!(polls(&app).len() == 1, "only the first poll yet");
        app.poll_tick(now + Duration::from_secs(300));
        assert_eq!(polls(&app).len(), 2);
        app.poll_answered(2, Err("poll: exited with code 1: gh: down".into()), now + Duration::from_secs(301));
        assert!(app.message.is_none(), "the same failure: said once");
        // A poll that succeeds ends it; the next failure is said again.
        app.poll_tick(now + Duration::from_secs(601));
        app.poll_answered(3, Ok(Some(answer(false, Some(60), "\"e0\""))), now + Duration::from_secs(602));
        assert!(app.poll.failing.is_none());
        app.poll_tick(now + Duration::from_secs(662));
        app.poll_answered(4, Err("down".into()), now + Duration::from_secs(663));
        assert!(app.message.is_some());
    }

    #[test]
    fn every_account_failing_is_a_failed_poll_one_is_said_and_the_rest_watched() {
        let mut all = answer(false, Some(60), "\"e0\"");
        all.accounts = vec![account("me", Some("Bad credentials (HTTP 401)"))];
        let (app, now) = started(all);
        assert!(
            app.message
                .as_ref()
                .unwrap()
                .text
                .starts_with("Not watching GitHub notifications: me@github.com (Bad credentials")
        );
        assert!(app.poll.next.is_some_and(|t| t >= now + Duration::from_secs(299)), "waits the refresh interval");

        let mut some = answer(true, Some(60), "\"e1\"");
        some.accounts = vec![account("me", None), account("pat", Some("Resource not accessible (HTTP 403)"))];
        let (mut app, now) = started(answer(false, Some(60), "\"e0\""));
        app.poll_tick(now + Duration::from_secs(60));
        app.effects.clear();
        app.poll_answered(2, Ok(Some(some.clone())), now + Duration::from_secs(61));
        assert_eq!(
            app.message.as_ref().unwrap().text,
            "Not watching the notifications of pat@github.com (Resource not accessible (HTTP 403))"
        );
        assert_eq!(refreshes(&app), 1, "the others' change counts");
        assert_eq!(app.poll.next, Some(now + Duration::from_secs(121)), "at GitHub's interval");
        app.message = None;
        app.on_worker(WorkerMsg::Status { cached: false, result: Ok(Default::default()) });
        app.poll_tick(now + Duration::from_secs(121));
        app.poll_answered(3, Ok(Some(some)), now + Duration::from_secs(122));
        assert!(app.message.is_none(), "said once");
    }

    /// A different failure is said, even while another one stands: one account failing, then all of them.
    #[test]
    fn a_new_failure_is_said_while_another_stands() {
        let mut one = answer(false, Some(60), "\"e0\"");
        one.accounts = vec![account("me", None), account("pat", Some("Resource not accessible (HTTP 403)"))];
        let (mut app, now) = started(one.clone());
        assert!(app.message.as_ref().unwrap().text.starts_with("Not watching the notifications of pat@github.com"));
        app.message = None;
        let mut all = one.clone();
        all.accounts[0] = account("me", Some("Bad credentials (HTTP 401)"));
        app.poll_tick(now + Duration::from_secs(60));
        app.poll_answered(2, Ok(Some(all.clone())), now + Duration::from_secs(61));
        let said = app.message.as_ref().map(|m| m.text.clone()).unwrap_or_default();
        assert!(said.starts_with("Not watching GitHub notifications: me@github.com (Bad credentials"), "{said}");
        // The same again: not said again.
        app.message = None;
        app.poll_tick(now + Duration::from_secs(3600));
        app.poll_answered(3, Ok(Some(all)), now + Duration::from_secs(3601));
        assert!(app.message.is_none());
        // Back to one account failing: a change, said.
        app.poll_tick(now + Duration::from_secs(7200));
        app.poll_answered(4, Ok(Some(one)), now + Duration::from_secs(7201));
        assert!(app.message.as_ref().is_some_and(|m| m.text.starts_with("Not watching the notifications of pat")));
    }

    /// A failed poll waits `dash.refresh_minutes`, but never less than a minute.
    #[test]
    fn a_failed_poll_waits_a_minute_at_least() {
        let mut app = app();
        app.config.refresh_minutes = 0.1;
        app.start();
        let now = Instant::now();
        app.poll_answered(1, Err("down".into()), now);
        assert_eq!(app.poll.next, Some(now + MIN_INTERVAL));
        app.config.refresh_minutes = 2.0;
        app.poll_tick(now + MIN_INTERVAL);
        app.poll_answered(2, Err("down".into()), now + MIN_INTERVAL);
        assert_eq!(app.poll.next, Some(now + MIN_INTERVAL + Duration::from_secs(120)));
    }

    #[test]
    fn nothing_to_poll_stops_the_polls() {
        let mut app = app();
        app.start();
        app.poll_answered(1, Ok(None), Instant::now());
        assert!(!app.watching());
        app.effects.clear();
        app.poll_tick(Instant::now() + Duration::from_secs(3600));
        assert!(polls(&app).is_empty());
    }

    #[test]
    fn turning_watch_notifications_off_stops_the_polls() {
        let (mut app, now) = started(answer(false, Some(60), "\"e0\""));
        app.config.watch_notifications = false;
        app.poll_tick(now + Duration::from_secs(60));
        assert!(polls(&app).is_empty());
        app.config.watch_notifications = true;
        app.poll_tick(now + Duration::from_secs(61));
        assert_eq!(polls(&app).len(), 1);
    }
}
