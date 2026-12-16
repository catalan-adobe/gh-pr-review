//! `gh-pr-review-dash`: a terminal dashboard for `gh pr-review`.
//!
//! A thin client: it reads `gh pr-review status --json` and `show <PR> --json` and computes
//! nothing about reviews. It runs `gh pr-review <PR>` rounds and previews as background jobs.

// Jobs run in sessions and process groups of their own (setsid, kill), as the CLI they run is Bash.
#[cfg(not(unix))]
compile_error!("gh-pr-review-dash runs on Unix (macOS, Linux)");

pub mod actions;
pub mod actions_app;
pub mod app;
pub mod cli;
pub mod config;
pub mod config_edit;
pub mod grouping;
pub mod handover;
pub mod ignore;
pub mod inbox_app;
pub mod jobs;
pub mod jobs_app;
pub mod jobs_worker;
pub mod keys;
pub mod lanes_app;
pub mod launcher;
pub mod model;
pub mod mouse_app;
pub mod mute_stale;
pub mod organize;
pub mod organize_app;
pub mod poll_app;
pub mod run_model;
pub mod sys;
pub mod tab;
pub mod theme;
pub mod turn_reads;
pub mod ui;

/// Everything the event loop reacts to, on one channel.
#[derive(Debug)]
pub enum Event {
    Term(crossterm::event::Event),
    Tick,
    Worker(app::WorkerMsg),
}
