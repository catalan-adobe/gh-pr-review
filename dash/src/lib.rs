//! `gh-pr-review-dash`: a terminal dashboard for `gh pr-review`.
//!
//! A thin client: it reads `gh pr-review status --json` and `show <PR> --json` and computes
//! nothing about reviews. Phase D1 is read-only.

// Jobs run in sessions and process groups of their own (setsid, kill), as the CLI they run is Bash.
#[cfg(not(unix))]
compile_error!("gh-pr-review-dash runs on Unix (macOS, Linux)");

pub mod app;
pub mod cli;
pub mod config;
pub mod jobs;
pub mod jobs_app;
pub mod keys;
pub mod launcher;
pub mod model;
pub mod sys;
pub mod theme;
pub mod ui;

/// Everything the event loop reacts to, on one channel.
#[derive(Debug)]
pub enum Event {
    Term(crossterm::event::Event),
    Tick,
    Worker(app::WorkerMsg),
}
