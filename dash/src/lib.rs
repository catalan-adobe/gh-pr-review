//! `gh-pr-review-dash`: a terminal dashboard for `gh pr-review`.
//!
//! A thin client: it reads `gh pr-review status --json` and `show <PR> --json` and computes
//! nothing about reviews. Phase D1 is read-only.

pub mod app;
pub mod cli;
pub mod config;
pub mod keys;
pub mod model;
#[cfg(unix)]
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
