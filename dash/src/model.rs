//! Types for the JSON that `gh pr-review status --json`, `show <PR> --json` and `shepherd inbox --json` print.
//!
//! The dashboard computes nothing about reviews: labels, flags, turns, next actions and holds come from the CLI.
//! Unknown fields are ignored and unknown enum values map to an `Other` variant, so a newer
//! CLI with additive changes still works. A different `schema` major version is refused.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::fmt;

/// The schema major version this dashboard reads.
pub const SCHEMA: u64 = 1;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DataError {
    /// The document is not JSON, or does not match the schema.
    Parse(String),
    /// The document has no `schema` field.
    NoSchema,
    /// The document has another schema major version.
    Schema { found: u64 },
}

impl fmt::Display for DataError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DataError::Parse(e) => write!(f, "invalid JSON: {e}"),
            DataError::NoSchema => write!(f, "no \"schema\" field (this dashboard reads schema {SCHEMA})"),
            DataError::Schema { found } => write!(
                f,
                "schema {found} is not supported: this dashboard reads schema {SCHEMA}; update {}",
                if *found > SCHEMA { "gh-pr-review-dash" } else { "gh-pr-review" }
            ),
        }
    }
}

impl std::error::Error for DataError {}

fn check_schema(text: &str) -> Result<(), DataError> {
    #[derive(Deserialize)]
    struct Probe {
        schema: Option<serde_json::Value>,
    }
    let probe: Probe = serde_json::from_str(text).map_err(|e| DataError::Parse(e.to_string()))?;
    let major = match probe.schema {
        None | Some(serde_json::Value::Null) => return Err(DataError::NoSchema),
        Some(serde_json::Value::Number(n)) => {
            n.as_u64().or_else(|| n.as_f64().map(|f| f.trunc() as u64)).ok_or(DataError::NoSchema)?
        }
        // Accept "1" or "1.2" as well: only the major part matters.
        Some(serde_json::Value::String(s)) => {
            s.split('.').next().and_then(|m| m.trim().parse().ok()).ok_or(DataError::NoSchema)?
        }
        Some(_) => return Err(DataError::NoSchema),
    };
    if major != SCHEMA {
        return Err(DataError::Schema { found: major });
    }
    Ok(())
}

/// Parses `status --json`.
pub fn parse_status(text: &str) -> Result<Status, DataError> {
    check_schema(text)?;
    serde_json::from_str(text).map_err(|e| DataError::Parse(e.to_string()))
}

/// Parses `show <PR> --json`.
pub fn parse_show(text: &str) -> Result<Show, DataError> {
    check_schema(text)?;
    serde_json::from_str(text).map_err(|e| DataError::Parse(e.to_string()))
}

/// Parses `shepherd inbox --json`.
pub fn parse_inbox(text: &str) -> Result<Inbox, DataError> {
    check_schema(text)?;
    serde_json::from_str(text).map_err(|e| DataError::Parse(e.to_string()))
}

/// Parses `poll`: whether GitHub's notifications changed since the last poll.
pub fn parse_poll(text: &str) -> Result<Poll, DataError> {
    check_schema(text)?;
    serde_json::from_str(text).map_err(|e| DataError::Parse(e.to_string()))
}

/// `gh pr-review poll [--since <etags>]`: one conditional call per account on GitHub's notifications.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Poll {
    pub schema: serde_json::Value,
    /// An account's notifications changed since the ETags given: the list may have too.
    #[serde(default)]
    pub changed: bool,
    /// The seconds GitHub asks to wait before the next poll (its `X-Poll-Interval`).
    #[serde(default)]
    pub interval: Option<u64>,
    /// `"<host> <login>"` → the ETag to give the next poll (`--since`): opaque here.
    #[serde(default, deserialize_with = "nullable")]
    pub etags: BTreeMap<String, String>,
    /// Each account polled: `ok: false` with its error when it could not be.
    #[serde(default, deserialize_with = "nullable")]
    pub accounts: Vec<Account>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Status {
    pub schema: serde_json::Value,
    #[serde(default)]
    pub generated_at: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub accounts: Vec<Account>,
    #[serde(default, deserialize_with = "nullable")]
    pub hidden: Hidden,
    /// The review worktrees of merged or closed PRs; `None` when the CLI could not tell (`null`), never 0.
    #[serde(default)]
    pub gc_candidates: Option<u32>,
    #[serde(default, deserialize_with = "nullable")]
    pub prs: Vec<Pr>,
    /// The config's lanes, in its order, empty ones too. `None` from an older CLI, which knows no holds.
    #[serde(default)]
    pub lanes: Option<Vec<Lane>>,
}

impl Status {
    pub fn find(&self, key: &str) -> Option<&Pr> {
        self.prs.iter().find(|p| p.key == key)
    }

    pub fn find_icase(&self, key: &str) -> Option<&Pr> {
        self.find(key).or_else(|| self.prs.iter().find(|p| p.key.eq_ignore_ascii_case(key)))
    }

    /// Whether the CLI reads the config's holds: it prints `lanes` (empty without any) and each PR's `hold`. An older
    /// one does not: a hold put there would neither show nor be undone here.
    pub fn holds_supported(&self) -> bool {
        self.lanes.is_some() || self.prs.iter().any(Pr::is_held)
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Account {
    pub host: String,
    #[serde(default)]
    pub user: Option<String>,
    #[serde(default = "yes")]
    pub ok: bool,
    #[serde(default)]
    pub error: Option<String>,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Hidden {
    #[serde(default)]
    pub bots: u32,
    #[serde(default)]
    pub stale: u32,
    #[serde(default)]
    pub ignored: u32,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Pr {
    pub key: String,
    /// `null` (a field GitHub answered with an error) reads as empty, as for the other strings.
    #[serde(default, deserialize_with = "nullable")]
    pub url: String,
    #[serde(default, deserialize_with = "nullable")]
    pub title: String,
    #[serde(default, deserialize_with = "nullable")]
    pub author: String,
    #[serde(default)]
    pub account: Option<String>,
    /// The head commit (`headRefOid`); missing from an older CLI.
    #[serde(default)]
    pub head: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub roles: Vec<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub draft: bool,
    #[serde(default)]
    pub checks: Option<String>,
    #[serde(default)]
    pub size: Option<Size>,
    #[serde(default)]
    pub created_at: Option<String>,
    #[serde(default)]
    pub updated_at: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub turn: Turn,
    /// The next action. Older CLIs don't emit it: `stage` and `verb` read the turn then.
    #[serde(default)]
    pub next: Option<Next>,
    /// On hold, by itself or through its lane; `None` when not.
    #[serde(default)]
    pub hold: Option<Hold>,
    /// The lane's name.
    #[serde(default)]
    pub lane: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub label: Label,
    #[serde(default, deserialize_with = "nullable")]
    pub flags: Vec<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub rounds: Vec<RoundSummary>,
    #[serde(default, deserialize_with = "nullable")]
    pub threads: ThreadCounts,
    #[serde(default)]
    pub restart_of: Option<String>,
    #[serde(default)]
    pub superseded_by: Option<String>,
    #[serde(default)]
    pub worktree: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub shepherd_pending: u32,
    /// The loop check for the next round (`--check --json`), or `null`.
    #[serde(default)]
    pub loop_check: Option<LoopDecision>,
}

impl Pr {
    pub fn pr_ref(&self) -> PrRef {
        PrRef::parse(&self.key)
    }

    /// Blocking count per round: a count, no code review (Rethink), or unknown.
    pub fn blocking_series(&self) -> Vec<Blocking> {
        self.rounds.iter().map(RoundSummary::blocking_value).collect()
    }

    pub fn is_superseded(&self) -> bool {
        self.superseded_by.is_some() || self.label == Label::Superseded
    }

    /// The stage of the next action; from the turn with an older CLI (mine or to merge: NOW, else WAIT).
    pub fn stage(&self) -> Stage {
        match &self.next {
            Some(n) => n.stage,
            None if matches!(self.turn.who, Who::Me | Who::Merge) => Stage::Now,
            None => Stage::Wait,
        }
    }

    /// What the row says to do next: the next action's text, or the turn's reason with an older CLI.
    pub fn verb(&self) -> &str {
        match &self.next {
            Some(n) => &n.text,
            None => self.turn.reason.as_deref().unwrap_or_default(),
        }
    }

    /// When the PR entered its stage, as well as the CLI can tell.
    pub fn since(&self) -> Option<&str> {
        self.next.as_ref().and_then(|n| n.since.as_deref())
    }

    pub fn is_held(&self) -> bool {
        self.hold.is_some()
    }

    /// My turn, as the turn tells it: a superseded PR's is not.
    pub fn my_turn(&self) -> bool {
        self.turn.who == Who::Me && !self.is_superseded()
    }
}

/// The parts of a PR key `host/owner/repo#number`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PrRef {
    pub host: String,
    pub owner: String,
    pub repo: String,
    pub number: String,
}

impl PrRef {
    pub fn parse(key: &str) -> PrRef {
        let (path, number) = key.rsplit_once('#').unwrap_or((key, ""));
        let mut parts: Vec<&str> = path.split('/').collect();
        let repo = parts.pop().unwrap_or_default().to_string();
        let owner = parts.pop().unwrap_or_default().to_string();
        let host = parts.join("/");
        PrRef { host, owner, repo, number: number.to_string() }
    }

    /// A compact `repo#number` reference.
    pub fn short(&self) -> String {
        format!("{}#{}", self.repo, self.number)
    }

    /// `owner/repo#number`.
    pub fn full(&self) -> String {
        if self.owner.is_empty() { self.short() } else { format!("{}/{}#{}", self.owner, self.repo, self.number) }
    }
}

/// A PR's size. A count GitHub answered with an error is `null`: unknown, shown as `?`, never 0.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Size {
    #[serde(default)]
    pub additions: Option<u64>,
    #[serde(default)]
    pub deletions: Option<u64>,
    #[serde(default)]
    pub files: Option<u64>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Turn {
    #[serde(default, deserialize_with = "nullable")]
    pub who: Who,
    #[serde(default)]
    pub reason: Option<String>,
    /// An opaque key for the reason it is my turn. Older CLIs don't emit it.
    #[serde(default)]
    pub event: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum Who {
    Me,
    Author,
    Merge,
    #[default]
    #[serde(other)]
    Others,
}

/// A PR's next action: `stage`, `action` (a stable name), the text the row shows, and since when (`null` when the CLI
/// can't tell).
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Next {
    #[serde(default, deserialize_with = "nullable")]
    pub stage: Stage,
    #[serde(default)]
    pub action: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub text: String,
    #[serde(default)]
    pub since: Option<String>,
}

/// Whose move it is: mine now, mine to hand off (find a reviewer, ask again, mark ready), or someone else's. An
/// unknown stage reads as WAIT.
#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum Stage {
    Now,
    Hand,
    #[default]
    #[serde(other)]
    Wait,
}

impl Stage {
    pub const ALL: [Stage; 3] = [Stage::Now, Stage::Hand, Stage::Wait];

    /// The stage cell's text, which carries the meaning without color.
    pub fn name(self) -> &'static str {
        match self {
            Stage::Now => "NOW",
            Stage::Hand => "HAND",
            Stage::Wait => "WAIT",
        }
    }
}

/// A PR's hold: its own, or its lane's (`lane`, the lane's name; then `note` and `since` are the lane's).
#[derive(Debug, Clone, Deserialize, Default, PartialEq, Eq)]
pub struct Hold {
    #[serde(default)]
    pub note: Option<String>,
    /// The day it was put on hold, `YYYY-MM-DD`.
    #[serde(default)]
    pub since: Option<String>,
    #[serde(default)]
    pub lane: Option<String>,
}

/// A lane of the config, and its hold (`lane` is `None` there).
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Lane {
    #[serde(default, deserialize_with = "nullable")]
    pub name: String,
    #[serde(default)]
    pub hold: Option<Hold>,
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq, Hash)]
#[serde(rename_all = "kebab-case")]
pub enum Label {
    Ready,
    Early,
    Converging,
    NitLoop,
    Churning,
    /// The last code review's blocking count is unknown (null): never ready, never bad.
    Unknown,
    New,
    InReview,
    Stale,
    Superseded,
    #[default]
    #[serde(other)]
    Other,
}

impl Label {
    pub fn name(self) -> &'static str {
        match self {
            Label::Ready => "Ready",
            Label::Early => "Early",
            Label::Converging => "Converging",
            Label::NitLoop => "Nit loop",
            Label::Churning => "Churning",
            Label::Unknown => "Unknown",
            Label::New => "New",
            Label::InReview => "In review",
            Label::Stale => "Stale",
            Label::Superseded => "Superseded",
            Label::Other => "Other",
        }
    }
}

/// A round's blocking count (Critical + Important), as the sparkline and the tables show it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Blocking {
    Count(u32),
    /// A round without a code review (a Rethink): no count, and none expected.
    NoReview,
    /// A code review whose count is unknown (`null`): shown as `?`, never as 0.
    Unknown,
}

impl Blocking {
    pub fn count(self) -> Option<u32> {
        match self {
            Blocking::Count(n) => Some(n),
            _ => None,
        }
    }
}

/// One round in `status --json`: the list's sparkline and the Rounds tab before `show` loads.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct RoundSummary {
    #[serde(default)]
    pub round: u32,
    #[serde(default)]
    pub at: Option<String>,
    #[serde(default)]
    pub head: Option<String>,
    #[serde(default)]
    pub approach: Option<String>,
    #[serde(default)]
    pub ready: Option<String>,
    /// `false` for a round without a code review. Missing: read from `approach` (`rethink`).
    #[serde(default)]
    pub code_review: Option<bool>,
    #[serde(default)]
    pub critical: Option<u32>,
    #[serde(default)]
    pub important: Option<u32>,
    #[serde(default)]
    pub minor: Option<u32>,
    #[serde(default)]
    pub blocking: Option<u32>,
    #[serde(default)]
    pub source: Option<String>,
}

/// Whether two lists of a PR's rounds name the same rounds: each the same number, time and head. A round posted
/// since, or one GitHub no longer has, makes them differ.
pub fn same_rounds(a: &[RoundSummary], b: &[RoundSummary]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| x.round == y.round && x.at == y.at && x.head == y.head)
}

impl RoundSummary {
    pub fn is_rethink(&self) -> bool {
        match self.code_review {
            Some(review) => !review,
            None => self.approach.as_deref() == Some("rethink"),
        }
    }

    pub fn blocking_value(&self) -> Blocking {
        if self.is_rethink() { Blocking::NoReview } else { self.blocking.map_or(Blocking::Unknown, Blocking::Count) }
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct ThreadCounts {
    #[serde(default)]
    pub open: u32,
    #[serde(default)]
    pub outdated_unresolved: u32,
    #[serde(default)]
    pub resolved: u32,
}

/// The loop check for the next round, as `gh pr-review <PR> --check --json` prints it (`loop_decide` in
/// `lib/loop.jq`): `status --json` carries it as a PR's `loop_check`, `show --json` as `decision`.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct LoopDecision {
    #[serde(default)]
    pub next_round: Option<u32>,
    /// One label per round, oldest first; `rethink` for a round without a code review (read as `Other`).
    #[serde(default, deserialize_with = "nullable")]
    pub labels: Vec<Label>,
    #[serde(default)]
    pub label: Option<Label>,
    #[serde(default, deserialize_with = "nullable")]
    pub flags: Vec<String>,
    /// Blocking count per round, `null` for a Rethink or an unknown count.
    #[serde(default, deserialize_with = "nullable")]
    pub series: Vec<Option<u32>>,
    /// `run`, `warn`, `stop` or `nothing-new`.
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub suggestion: Option<String>,
    /// The merge check's answer, which `--check --json` adds (`null` when it could not be read); absent from the loop
    /// checks of `status` and `show`.
    #[serde(default)]
    pub merge: Option<MergeCheck>,
}

/// Whether GitHub can merge the PR as it is (`merge_gate_assess` in `lib/merge-gate.sh`), with the notice a round would
/// post to its author when it can't.
#[derive(Debug, Clone, Deserialize, Default, PartialEq, Eq)]
pub struct MergeCheck {
    /// `merge`, `stop`, `closed` or `unknown`.
    #[serde(default)]
    pub verdict: String,
    /// For a stop: `conflicts`, `behind` or `rebase`; for closed: `merged` or `closed`.
    #[serde(default)]
    pub reason: Option<String>,
    /// GitHub's `mergeStateStatus`.
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub head: Option<String>,
    #[serde(default)]
    pub base: Option<String>,
    #[serde(default)]
    pub branch: Option<String>,
    #[serde(default)]
    pub author: Option<String>,
    /// The notice's exact text, for a stop on a PR that is not the account's own.
    #[serde(default)]
    pub notice: Option<String>,
    /// The notice's revision: `notice --revision` posts it only while it is this text.
    #[serde(default)]
    pub revision: Option<String>,
    /// Whether the account already posted this notice: `yes`, `no` or `unknown` (the comments could not be read).
    #[serde(default)]
    pub told: Option<String>,
}

impl MergeCheck {
    /// Why the PR can't be merged, in a few words.
    pub fn why(&self) -> String {
        let base = self.base.as_deref().unwrap_or("its base");
        let branch = self.branch.as_deref().unwrap_or("the branch");
        match self.reason.as_deref() {
            Some("conflicts") => format!("merge conflicts with {base}"),
            Some("behind") => format!("{branch} is behind {base}, which requires an up-to-date branch"),
            Some("rebase") => format!("can't be rebased onto {base}, the only merge method allowed"),
            Some("merged") => "it is merged".into(),
            Some("closed") => "it is closed".into(),
            _ => "GitHub can't merge it as it is".into(),
        }
    }

    /// The notice to offer: one with its revision, that the author has not been given yet.
    pub fn postable(&self) -> Option<(&str, &str)> {
        match (&self.notice, &self.revision, self.told.as_deref()) {
            (Some(n), Some(r), told) if told != Some("yes") => Some((n.as_str(), r.as_str())),
            _ => None,
        }
    }
}

/// `show <PR> --json`: what only the detail pane needs. Its `rounds` are the round records as
/// `gh pr-review rounds <PR> --json` prints them (`records` there), each with its review `body`;
/// `decision` and `ignored` are that command's too.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Show {
    pub schema: serde_json::Value,
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default, alias = "records", deserialize_with = "nullable")]
    pub rounds: Vec<RoundRecord>,
    /// Boxed: it would make every `Show` (and every worker message) twice as large.
    #[serde(default)]
    pub decision: Option<Box<LoopDecision>>,
    #[serde(default, deserialize_with = "nullable")]
    pub ignored: Vec<Ignored>,
    #[serde(default, deserialize_with = "nullable")]
    pub threads: Vec<Thread>,
}

impl Show {
    pub fn latest(&self) -> Option<&RoundRecord> {
        self.rounds.iter().max_by_key(|r| r.round)
    }

    /// The newest round with a code review: the one whose findings count.
    pub fn latest_code_review(&self) -> Option<&RoundRecord> {
        self.rounds.iter().filter(|r| r.is_code_review()).max_by_key(|r| r.round)
    }

    /// A round's loop label: the CLI's label for it now (`decision.labels`, oldest first), else the one its
    /// record was posted with (`loop.label`). `None` for a round without a code review.
    pub fn label_of(&self, round: u32) -> Option<Label> {
        let i = self.rounds.iter().position(|r| r.round == round)?;
        let record = &self.rounds[i];
        if !record.is_code_review() {
            return None;
        }
        let now = self.decision.as_ref().and_then(|d| d.labels.get(i)).copied().filter(|l| *l != Label::Other);
        now.or_else(|| record.loop_state.as_ref().and_then(|l| l.label))
    }
}

/// A generated review left out of the rounds: its author is not a member or collaborator of the repo.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Ignored {
    #[serde(default)]
    pub login: Option<String>,
    #[serde(default)]
    pub association: Option<String>,
}

/// A round record (`round.json`, the hidden marker, or a backfill), as `rounds --json` prints it.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct RoundRecord {
    #[serde(default)]
    pub round: u32,
    /// `model` (the findings block), `parsed` (the Markdown) or `backfill` (an old review, or a marker without
    /// its counts).
    #[serde(default)]
    pub source: Option<String>,
    /// `full`, `incremental` or `rebased`.
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub mode_reason: Option<String>,
    #[serde(default)]
    pub reviewer: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub review_id: Option<u64>,
    #[serde(default)]
    pub posted_at: Option<String>,
    #[serde(default)]
    pub base_sha: Option<String>,
    #[serde(default)]
    pub head_sha: Option<String>,
    #[serde(default)]
    pub previous_head_sha: Option<String>,
    /// Not in the record: `show` counts the commits since the previous round.
    #[serde(default)]
    pub commits_since: Option<u32>,
    #[serde(default)]
    pub approach: Option<String>,
    #[serde(default)]
    pub ready: Option<String>,
    /// The review said Yes, and the record overrode it: a Critical finding was open (before Critical-only approval:
    /// any blocking finding, Critical or Important).
    #[serde(default, deserialize_with = "nullable")]
    pub ready_overridden: bool,
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub preview: bool,
    /// `false` for a round without a code review (a Rethink).
    #[serde(default)]
    pub code_review: Option<bool>,
    /// The round ran past a loop-check stop (`--force-round`).
    #[serde(default, deserialize_with = "nullable")]
    pub forced: bool,
    /// Missing (`None`) when the list was dropped; see `has_findings_list`.
    #[serde(default)]
    pub findings: Option<Vec<Finding>>,
    #[serde(default, deserialize_with = "nullable")]
    pub findings_dropped: bool,
    #[serde(default, deserialize_with = "nullable")]
    pub later: Vec<LaterItem>,
    #[serde(default)]
    pub last_ids: Option<LastIds>,
    #[serde(default, deserialize_with = "nullable")]
    pub counts: Counts,
    /// The loop label and check when the round was posted (from incremental rounds on).
    #[serde(default, rename = "loop")]
    pub loop_state: Option<RoundLoop>,
    /// Not in the record: the posted review, Markdown.
    #[serde(default)]
    pub body: Option<String>,
}

impl RoundRecord {
    pub fn is_code_review(&self) -> bool {
        self.code_review != Some(false)
    }

    /// False when the list was dropped (cut from a marker, or a round whose record failed): an empty list is a
    /// round with no findings, a missing one is unknown.
    pub fn has_findings_list(&self) -> bool {
        self.findings.is_some() && !self.findings_dropped
    }

    pub fn findings(&self) -> &[Finding] {
        self.findings.as_deref().unwrap_or_default()
    }

    pub fn blocking(&self) -> Blocking {
        if !self.is_code_review() {
            Blocking::NoReview
        } else {
            self.counts.open_blocking.map_or(Blocking::Unknown, Blocking::Count)
        }
    }
}

/// A record's counts. Every value can be `null`: unknown, never 0.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Counts {
    #[serde(default)]
    pub open_blocking: Option<u32>,
    #[serde(default)]
    pub critical: Option<u32>,
    #[serde(default)]
    pub important: Option<u32>,
    #[serde(default)]
    pub minor: Option<u32>,
    #[serde(default)]
    pub new: Option<u32>,
    #[serde(default)]
    pub fixed: Option<u32>,
    #[serde(default)]
    pub declined: Option<u32>,
    #[serde(default)]
    pub regressed: Option<u32>,
    #[serde(default)]
    pub later: Option<u32>,
    #[serde(default)]
    pub unverified: Option<u32>,
}

/// The highest finding (`F`) and Later (`L`) numbers the history used.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct LastIds {
    #[serde(default, rename = "F")]
    pub f: Option<u32>,
    #[serde(default, rename = "L")]
    pub l: Option<u32>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct RoundLoop {
    #[serde(default)]
    pub label: Option<Label>,
    #[serde(default, deserialize_with = "nullable")]
    pub flags: Vec<String>,
    /// The loop check's decision before the round: `run`, `warn` or `stop`.
    #[serde(default)]
    pub decision: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Finding {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub severity: Severity,
    #[serde(default, deserialize_with = "nullable")]
    pub status: FindingStatus,
    #[serde(default)]
    pub first_round: Option<u32>,
    #[serde(default, deserialize_with = "nullable")]
    pub in_delta: bool,
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    /// Left out of a marker when the review does not show it as is.
    #[serde(default)]
    pub title: Option<String>,
    /// Carried from the last round: the reviewer did not re-check it.
    #[serde(default, deserialize_with = "nullable")]
    pub unverified: bool,
}

/// Where a finding is listed in the Findings tab.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FindingGroup {
    Open,
    New,
    Regressed,
    Later,
    Fixed,
    Declined,
    Other,
}

impl FindingGroup {
    pub fn title(self) -> &'static str {
        match self {
            FindingGroup::Open => "Open",
            FindingGroup::New => "New",
            FindingGroup::Regressed => "Regressed",
            FindingGroup::Later => "Later",
            FindingGroup::Fixed => "Fixed",
            FindingGroup::Declined => "Declined",
            FindingGroup::Other => "Other",
        }
    }
}

/// A round's findings in the order the Findings tab lists them: Open, New, Regressed (each by severity), Later (as
/// findings), Fixed, Declined, Other. The tab's cursor counts in this order.
pub fn listed_findings(r: &RoundRecord) -> Vec<(FindingGroup, Finding)> {
    let mut sorted: Vec<&Finding> = r.findings().iter().collect();
    sorted.sort_by_key(|f| f.severity);
    let of = |status: FindingStatus| sorted.iter().filter(move |f| f.status == status).map(|f| (*f).clone());
    let mut out = Vec::new();
    for (g, s) in [
        (FindingGroup::Open, FindingStatus::Open),
        (FindingGroup::New, FindingStatus::New),
        (FindingGroup::Regressed, FindingStatus::Regressed),
    ] {
        out.extend(of(s).map(|f| (g, f)));
    }
    out.extend(r.later.iter().map(|l| {
        let f = Finding {
            id: l.id.clone(),
            severity: l.severity.unwrap_or_default(),
            file: l.file.clone(),
            line: l.line,
            title: l.title.clone(),
            ..Finding::default()
        };
        (FindingGroup::Later, f)
    }));
    for (g, s) in [
        (FindingGroup::Fixed, FindingStatus::Fixed),
        (FindingGroup::Declined, FindingStatus::Declined),
        (FindingGroup::Other, FindingStatus::Other),
    ] {
        out.extend(of(s).map(|f| (g, f)));
    }
    out
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct LaterItem {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub severity: Option<Severity>,
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    #[serde(default)]
    pub title: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "kebab-case")]
pub enum Severity {
    Critical,
    Important,
    #[default]
    #[serde(other)]
    Minor,
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum FindingStatus {
    Open,
    #[default]
    New,
    Regressed,
    Fixed,
    Declined,
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Thread {
    #[serde(default)]
    pub path: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    #[serde(default, deserialize_with = "nullable")]
    pub state: ThreadState,
    #[serde(default)]
    pub author: Option<String>,
    #[serde(default)]
    pub comments: Option<u32>,
    #[serde(default)]
    pub body: Option<String>,
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq)]
#[serde(rename_all = "kebab-case")]
pub enum ThreadState {
    #[default]
    Open,
    Outdated,
    Resolved,
    #[serde(other)]
    Other,
}

/// `shepherd inbox --json`: the pending proposals (drafts) of every PR, newest first.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Inbox {
    pub schema: serde_json::Value,
    #[serde(default)]
    pub generated_at: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub proposals: Vec<Proposal>,
}

impl Inbox {
    /// The pending drafts, newest first (the CLI's order, made sure of).
    pub fn pending(&self) -> Vec<&Proposal> {
        let mut v: Vec<&Proposal> = self.proposals.iter().filter(|p| p.is_pending()).collect();
        v.sort_by(|a, b| {
            let at = |p: &Proposal| p.created_at.as_deref().and_then(parse_time).unwrap_or(0);
            at(b).cmp(&at(a)).then_with(|| b.id.cmp(&a.id))
        });
        v
    }

    /// The PR's pending drafts, newest first.
    pub fn for_pr(&self, key: &str) -> Vec<&Proposal> {
        self.pending().into_iter().filter(|p| p.key.eq_ignore_ascii_case(key)).collect()
    }

    pub fn find(&self, id: &str) -> Option<&Proposal> {
        self.proposals.iter().find(|p| p.id == id)
    }
}

/// One proposal of the shepherd: an action from its catalog, the reason, its risk, and what approving it posts
/// (`preview`), whose `revision` approve checks.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Proposal {
    pub id: String,
    /// The PR's key, `host/owner/repo#N`.
    #[serde(default, deserialize_with = "nullable")]
    pub key: String,
    #[serde(default, deserialize_with = "nullable")]
    pub url: String,
    #[serde(default, deserialize_with = "nullable")]
    pub title: String,
    /// The account that listed the PR, which posts it.
    #[serde(default)]
    pub account: Option<ProposalAccount>,
    #[serde(default, deserialize_with = "nullable")]
    pub action: String,
    #[serde(default, deserialize_with = "nullable")]
    pub reason: String,
    #[serde(default)]
    pub created_at: Option<String>,
    /// `pending` in the inbox (`applied`, `rejected`, `stale` otherwise).
    #[serde(default, deserialize_with = "nullable")]
    pub state: String,
    #[serde(default)]
    pub model: Option<String>,
    /// A nudge's reviewers, whose review it re-requests.
    #[serde(default, deserialize_with = "nullable")]
    pub reviewers: Vec<String>,
    /// `issue.follow-ups`: the issue's title.
    #[serde(default)]
    pub issue_title: Option<String>,
    /// The action's risk in the CLI's catalog (`low`, `none`…); `None` for an action not in it.
    #[serde(default)]
    pub risk: Option<String>,
    /// What approving it does, in order, each text exactly as the CLI posts it; `[]` for `none`. `None` when the CLI
    /// could not render it (its text can't be read): it can't be approved here.
    #[serde(default)]
    pub preview: Option<Vec<PreviewStep>>,
    /// The digest of what approving it posts, where and as whom: `shepherd approve --revision` posts only while it is
    /// this one.
    #[serde(default)]
    pub revision: Option<String>,
    /// The text it posts (the `.md`); `null` for `none`, which posts nothing.
    #[serde(default)]
    pub md_path: Option<String>,
    #[serde(default)]
    pub json_path: Option<String>,
}

/// One step of what approving a draft does (`preview` in `shepherd inbox --json`): a `comment` on the PR, an `issue` in
/// its repo, a `review-request`. `target`: the PR's key, or the repo (`host/owner/repo`) for an issue.
#[derive(Debug, Clone, Deserialize, Default, PartialEq, Eq)]
pub struct PreviewStep {
    #[serde(default, deserialize_with = "nullable")]
    pub kind: String,
    #[serde(default, deserialize_with = "nullable")]
    pub target: String,
    /// An issue's title.
    #[serde(default)]
    pub title: Option<String>,
    /// The text posted, exactly (marker and footer included). In the comment that links a follow-up issue,
    /// [`ISSUE_URL`] stands for its URL.
    #[serde(default)]
    pub body: Option<String>,
    #[serde(default, deserialize_with = "nullable")]
    pub reviewers: Vec<String>,
}

/// What the preview of the comment that links a follow-up issue says instead of its URL, not known before it opens.
pub const ISSUE_URL: &str = "<issue URL>";

impl Proposal {
    pub fn is_pending(&self) -> bool {
        self.state.is_empty() || self.state == "pending"
    }

    pub fn pr_ref(&self) -> PrRef {
        PrRef::parse(&self.key)
    }

    pub fn risk(&self) -> Risk {
        Risk::of(self.risk.as_deref())
    }

    /// Whether what approving it posts is known, and its revision, which the approval is bound to.
    pub fn approvable(&self) -> bool {
        self.preview.is_some() && self.revision.as_deref().is_some_and(|r| !r.is_empty())
    }

    /// The account that posts it, `login on host`.
    pub fn account_text(&self) -> String {
        match &self.account {
            Some(a) if !a.user.is_empty() => format!("{} on {}", a.user, a.host),
            _ => "the account that listed the PR".into(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct ProposalAccount {
    #[serde(default, deserialize_with = "nullable")]
    pub host: String,
    #[serde(default, deserialize_with = "nullable")]
    pub user: String,
}

/// An action's risk, as the CLI's catalog rates it (`risk` in `shepherd inbox --json`; the tracking design's phase
/// 5). Approve is the default button of its dialog for `none`, `low` and `medium` only: a high risk, or one the CLI
/// does not give or this dashboard does not know, leaves Cancel the default.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Risk {
    None,
    Low,
    Medium,
    High,
    Unknown,
}

impl Risk {
    pub fn of(risk: Option<&str>) -> Risk {
        match risk {
            Some("none") => Risk::None,
            Some("low") => Risk::Low,
            Some("medium") => Risk::Medium,
            Some("high") => Risk::High,
            _ => Risk::Unknown,
        }
    }

    /// Whether Approve is its dialog's default button.
    pub fn approve_by_default(self) -> bool {
        matches!(self, Risk::None | Risk::Low | Risk::Medium)
    }

    pub fn name(self) -> &'static str {
        match self {
            Risk::None => "no risk",
            Risk::Low => "low risk",
            Risk::Medium => "medium risk",
            Risk::High => "high risk",
            Risk::Unknown => "risk unknown",
        }
    }
}

/// `null` reads as the default: the CLI prints `null` for an empty or unknown value.
fn nullable<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de> + Default,
{
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

/// Seconds since the Unix epoch for an RFC 3339 time such as `2026-11-26T09:12:00Z`.
pub fn parse_time(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() < 19 {
        return None;
    }
    let num = |r: std::ops::Range<usize>| -> Option<i64> { s.get(r)?.parse().ok() };
    let (y, mo, d) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (h, mi, se) = (num(11..13)?, num(14..16)?, num(17..19)?);
    if b[4] != b'-' || b[7] != b'-' || !(b[10] == b'T' || b[10] == b' ') {
        return None;
    }
    // Skip fractional seconds, then read the offset.
    let mut i = 19;
    if b.get(i) == Some(&b'.') {
        i += 1;
        while b.get(i).is_some_and(u8::is_ascii_digit) {
            i += 1;
        }
    }
    let offset = match b.get(i) {
        None | Some(b'Z') | Some(b'z') => 0,
        Some(c @ (b'+' | b'-')) => {
            let oh: i64 = s.get(i + 1..i + 3)?.parse().ok()?;
            let om: i64 = s.get(i + 4..i + 6)?.parse().ok()?;
            let sign = if *c == b'+' { 1 } else { -1 };
            sign * (oh * 3600 + om * 60)
        }
        _ => return None,
    };
    // Days from civil (Howard Hinnant).
    let y2 = if mo <= 2 { y - 1 } else { y };
    let era = y2.div_euclid(400);
    let yoe = y2 - era * 400;
    let mp = (mo + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + h * 3600 + mi * 60 + se - offset)
}

/// A short age such as `now`, `5m`, `3h`, `2d`, `6w`.
pub fn age(seconds: i64) -> String {
    let s = seconds.max(0);
    match s {
        0..60 => "now".into(),
        60..3600 => format!("{}m", s / 60),
        3600..86_400 => format!("{}h", s / 3600),
        86_400..1_209_600 => format!("{}d", s / 86_400),
        _ => format!("{}w", s / 604_800),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_times() {
        assert_eq!(parse_time("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(parse_time("2026-11-26T09:12:00Z"), Some(1_795_684_320));
        assert_eq!(parse_time("2026-11-26T10:12:00+01:00"), Some(1_795_684_320));
        assert_eq!(parse_time("2026-11-26T09:12:00.250Z"), Some(1_795_684_320));
        assert_eq!(parse_time("yesterday"), None);
    }

    #[test]
    fn ages() {
        assert_eq!(age(5), "now");
        assert_eq!(age(150), "2m");
        assert_eq!(age(7200), "2h");
        assert_eq!(age(3 * 86_400), "3d");
        assert_eq!(age(30 * 86_400), "4w");
    }

    #[test]
    fn pr_refs() {
        let r = PrRef::parse("github.com/acme/widgets#813");
        assert_eq!(r.host, "github.com");
        assert_eq!(r.short(), "widgets#813");
        assert_eq!(r.full(), "acme/widgets#813");
    }

    #[test]
    fn schema_mismatch_is_refused_with_both_versions() {
        let err = parse_status(r#"{"schema": 2, "prs": []}"#).unwrap_err();
        assert_eq!(err, DataError::Schema { found: 2 });
        let msg = err.to_string();
        assert!(msg.contains("schema 2") && msg.contains("schema 1"), "{msg}");
        assert_eq!(parse_status(r#"{"prs": []}"#).unwrap_err(), DataError::NoSchema);
        assert!(matches!(parse_status("not json"), Err(DataError::Parse(_))));
        assert!(parse_status(r#"{"schema": "1.3", "prs": []}"#).is_ok());
        assert!(matches!(parse_show(r#"{"schema": 3}"#), Err(DataError::Schema { found: 3 })));
    }

    #[test]
    fn unknown_values_do_not_fail() {
        let s = parse_status(
            r#"{"schema":1,"future":true,"prs":[{"key":"h/o/r#1","label":"brand-new","turn":{"who":"bot"}}]}"#,
        )
        .unwrap();
        assert_eq!(s.prs[0].label, Label::Other);
        assert_eq!(s.prs[0].turn.who, Who::Others);
    }

    #[test]
    fn rethink_rounds_have_no_blocking_value() {
        let r = RoundSummary { approach: Some("rethink".into()), blocking: Some(0), ..Default::default() };
        assert_eq!(r.blocking_value(), Blocking::NoReview);
        let r = RoundSummary { code_review: Some(false), blocking: None, ..Default::default() };
        assert_eq!(r.blocking_value(), Blocking::NoReview);
        // A code review without a count is unknown, never 0.
        let r = RoundSummary { approach: Some("sound".into()), blocking: None, ..Default::default() };
        assert_eq!(r.blocking_value(), Blocking::Unknown);
    }

    /// `gh pr-review rounds <PR> --json`, cut down, as the CLI prints it: a backfilled round, a model round with
    /// the loop, and a round whose record failed (unknown counts, no findings list).
    const ROUNDS_JSON: &str = r#"{
      "records": [
        {"schema":1,"source":"backfill","pr":{"host":"github.com","owner":"o","repo":"r","number":1},"round":1,
         "mode":"full","mode_reason":null,"reviewer":"a","model":"m","posted_at":"2026-11-26T15:51:39Z",
         "base_sha":null,"head_sha":"e958","previous_head_sha":null,"approach":"questionable","ready":"no",
         "ready_overridden":false,"decision":"comment","preview":false,"code_review":true,
         "findings":[{"id":"F1","severity":"important","status":"new","first_round":1,"in_delta":false,
                      "file":"a.sh","line":9,"title":"A title"}],
         "later":[],"last_ids":{"F":1,"L":0},
         "counts":{"open_blocking":1,"critical":0,"important":1,"minor":0,"new":1,"fixed":0,"declined":0,
                   "regressed":0,"later":0,"unverified":0},"review_id":6077063113},
        {"schema":1,"source":"model","round":2,"mode":"incremental",
         "mode_reason":"previous head is an ancestor of the head","approach":"sound","ready":"yes",
         "ready_overridden":true,"code_review":true,
         "findings":[{"id":"F1","severity":"important","status":"open","first_round":1,"in_delta":false,
                      "line":61,"unverified":true},
                     {"id":"F2","severity":"minor","status":"regressed","first_round":1,"in_delta":true,
                      "file":"b.sh","line":null,"title":null},
                     {"id":"F3","severity":"minor","status":"someday"}],
         "later":[{"id":"L1","severity":"important","file":"c.sh","line":99}],
         "counts":{"open_blocking":1,"critical":0,"important":1,"minor":1,"new":0,"fixed":0,"declined":0,
                   "regressed":1,"later":1,"unverified":1},
         "loop":{"label":"converging","flags":["too-big"],"decision":"run"},"forced":true,"future":{"x":1}},
        {"schema":1,"source":"backfill","round":3,"mode":"full","code_review":true,"later":[],
         "findings_dropped":true,"last_ids":{"F":2,"L":1},
         "counts":{"open_blocking":null,"critical":null,"important":null,"minor":null,"new":null,"fixed":null,
                   "declined":null,"regressed":null,"later":null,"unverified":null}},
        {"schema":1,"source":"model","round":4,"approach":"rethink","code_review":false,"findings":[],
         "counts":{"open_blocking":null},"loop":{"label":"rethink","flags":[],"decision":"stop"}}
      ],
      "decision":{"next_round":5,"labels":["early","early","unknown","rethink"],"label":"unknown","flags":[],
                  "series":[1,1,null,null],"decision":"run","reason":"unknown in round 3","suggestion":null},
      "ignored":[{"login":"x","association":"CONTRIBUTOR"}]
    }"#;

    #[test]
    fn reads_round_records_as_rounds_json_prints_them() {
        // `show --json` is `rounds --json` with a schema, a key, bodies and threads: `records` reads as `rounds`.
        let text = ROUNDS_JSON.replacen('{', r#"{"schema":1,"key":"github.com/o/r#1","#, 1);
        let show = parse_show(&text).unwrap();
        let [r1, r2, r3, r4] = &show.rounds[..] else { panic!("{} rounds", show.rounds.len()) };

        assert_eq!(r1.source.as_deref(), Some("backfill"));
        assert_eq!(r1.mode_reason, None);
        assert_eq!(r1.review_id, Some(6_077_063_113));
        assert_eq!(r1.blocking(), Blocking::Count(1));
        assert_eq!(r1.findings()[0].title.as_deref(), Some("A title"));

        assert_eq!(r2.mode_reason.as_deref(), Some("previous head is an ancestor of the head"));
        assert!(r2.ready_overridden && r2.forced);
        let state = r2.loop_state.as_ref().unwrap();
        assert_eq!((state.label, state.decision.as_deref()), (Some(Label::Converging), Some("run")));
        let f = r2.findings();
        assert!(f[0].unverified && f[0].title.is_none() && f[0].file.is_none());
        assert_eq!(f[1].status, FindingStatus::Regressed);
        assert_eq!(f[2].status, FindingStatus::Other);
        assert_eq!(r2.later[0].title, None);
        assert_eq!(r2.counts.unverified, Some(1));

        // Unknown counts and a dropped list: never 0, never "no findings".
        assert_eq!(r3.blocking(), Blocking::Unknown);
        assert_eq!(r3.counts.critical, None);
        assert!(!r3.has_findings_list() && r3.findings().is_empty());
        assert!(r1.has_findings_list());

        assert_eq!(r4.blocking(), Blocking::NoReview);
        assert_eq!(show.latest_code_review().map(|r| r.round), Some(3));

        let d = show.decision.as_ref().unwrap();
        assert_eq!(d.label, Some(Label::Unknown));
        assert_eq!(d.labels[3], Label::Other);
        assert_eq!(d.series, vec![Some(1), Some(1), None, None]);
        assert_eq!(show.label_of(3), Some(Label::Unknown));
        assert_eq!(show.label_of(4), None);
        assert_eq!(show.ignored[0].login.as_deref(), Some("x"));
    }

    #[test]
    fn gc_candidates_null_is_unknown_not_zero() {
        let gc = |json: &str| parse_status(json).unwrap().gc_candidates;
        assert_eq!(gc(r#"{"schema":1,"gc_candidates":3}"#), Some(3));
        assert_eq!(gc(r#"{"schema":1,"gc_candidates":0}"#), Some(0));
        assert_eq!(gc(r#"{"schema":1,"gc_candidates":null}"#), None);
        assert_eq!(gc(r#"{"schema":1}"#), None);
    }

    /// A PR field GitHub answered with an error is `null` in `status --json`: its counts are unknown, the PR is read.
    #[test]
    fn a_pr_with_null_fields_is_read() {
        let s = parse_status(
            r#"{"schema":1,"prs":[{"key":"h/o/r#1","title":null,"url":null,"author":null,"created_at":null,
                "draft":null,"checks":null,"size":{"additions":null,"deletions":4,"files":null}},{"key":"h/o/r#2"}]}"#,
        )
        .unwrap();
        let pr = &s.prs[0];
        let size = pr.size.as_ref().unwrap();
        assert_eq!((size.additions, size.deletions, size.files), (None, Some(4), None));
        assert!(pr.title.is_empty() && pr.url.is_empty() && pr.author.is_empty() && pr.created_at.is_none());
        assert_eq!(s.prs.len(), 2);
    }

    /// `shepherd inbox --json`, as the CLI prints it: newest first, the PR's drafts by key (any case), another schema
    /// refused, unknown fields and actions read.
    #[test]
    fn reads_the_inbox() {
        let inbox = parse_inbox(
            r#"{"schema":1,"generated_at":"2026-11-26T09:12:00Z","future":1,"proposals":[
              {"id":"r-1-261126T091200","key":"github.com/o/r#1","url":"https://github.com/o/r/pull/1","title":"T",
               "account":{"host":"github.com","user":"me"},"action":"comment.loop-check","reason":"why",
               "created_at":"2026-11-26T09:12:00Z","state":"pending","model":"m/x","reviewers":[],"issue_title":null,
               "risk":"low","revision":"abc","preview":[{"kind":"comment","target":"github.com/o/r#1","body":"Hi"}],
               "md_path":"/s/a.md","json_path":"/s/a.json"},
              {"id":"r-2-261126T101200","key":"GitHub.com/o/r#2","action":"issue.follow-ups","reason":null,
               "created_at":"2026-11-26T10:12:00Z","state":"pending","reviewers":null,"issue_title":"Follow-ups",
               "risk":"medium","revision":"def","preview":[{"kind":"issue","target":"github.com/o/r","title":"F",
               "body":"- [ ] x","future":1},{"kind":"comment","target":"github.com/o/r#2","body":"<issue URL>"},
               {"kind":"review-request","target":"github.com/o/r#2","reviewers":["ann"]}]},
              {"id":"r-1-261126T081200","key":"github.com/o/r#1","action":"pr.merge-it","state":"pending",
               "created_at":"2026-11-26T08:12:00Z","md_path":null,"risk":null,"preview":null,"revision":null}]}"#,
        )
        .unwrap();
        let ids: Vec<&str> = inbox.pending().iter().map(|p| p.id.as_str()).collect();
        assert_eq!(ids, ["r-2-261126T101200", "r-1-261126T091200", "r-1-261126T081200"]);
        assert_eq!(inbox.for_pr("github.com/o/r#2").len(), 1);
        let p = inbox.find("r-1-261126T091200").unwrap();
        assert_eq!(p.account_text(), "me on github.com");
        assert_eq!(p.md_path.as_deref(), Some("/s/a.md"));
        assert_eq!(p.risk(), Risk::Low);
        assert!(p.approvable());
        assert_eq!(p.revision.as_deref(), Some("abc"));
        let step = PreviewStep {
            kind: "comment".into(),
            target: "github.com/o/r#1".into(),
            body: Some("Hi".into()),
            ..PreviewStep::default()
        };
        assert_eq!(p.preview.as_deref(), Some(&[step][..]));
        let p2 = inbox.find("r-2-261126T101200").unwrap();
        assert_eq!((p2.reason.as_str(), p2.risk()), ("", Risk::Medium));
        assert_eq!(p2.issue_title.as_deref(), Some("Follow-ups"));
        let kinds: Vec<&str> = p2.preview.as_ref().unwrap().iter().map(|s| s.kind.as_str()).collect();
        assert_eq!(kinds, ["issue", "comment", "review-request"]);
        assert_eq!(p2.preview.as_ref().unwrap()[0].title.as_deref(), Some("F"));
        assert_eq!(p2.preview.as_ref().unwrap()[2].reviewers, ["ann"]);
        // No risk, no preview: the CLI's risk is unknown (Cancel the default), and it can't be approved here.
        let p3 = inbox.find("r-1-261126T081200").unwrap();
        assert_eq!(p3.risk(), Risk::Unknown);
        assert!(!p3.approvable());
        // The CLI's words, each: Approve by default for none, low and medium only.
        let defaults: Vec<bool> = [Some("none"), Some("low"), Some("medium"), Some("high"), Some("extreme"), None]
            .map(|r| Risk::of(r).approve_by_default())
            .to_vec();
        assert_eq!(defaults, [true, true, true, false, false, false]);
        assert!(matches!(parse_inbox(r#"{"schema":2,"proposals":[]}"#), Err(DataError::Schema { found: 2 })));
        assert_eq!(parse_inbox(r#"{"proposals":[]}"#).unwrap_err(), DataError::NoSchema);
        assert!(parse_inbox(r#"{"schema":1,"proposals":null}"#).unwrap().pending().is_empty());
    }

    /// `next`, `hold`, `lane` and `lanes`, as the CLI prints them; without them (an older CLI), the stage and the verb
    /// read the turn; an unknown stage is WAIT.
    #[test]
    fn next_hold_and_lanes() {
        let s = parse_status(
            r#"{"schema":1,"lanes":[{"name":"Docs","hold":{"note":"Q1","since":"2026-11-20"}},{"name":"Proxy","hold":null}],
                "prs":[{"key":"h/o/r#1","next":{"stage":"hand","action":"find-reviewer","text":"Find a reviewer","since":null},
                        "hold":{"note":"Q1","since":"2026-11-20","lane":"Docs"},"lane":"Docs"},
                       {"key":"h/o/r#2","turn":{"who":"merge","reason":"approved"}},
                       {"key":"h/o/r#3","turn":{"who":"author","reason":"yours to fix"},"hold":null,"lane":null},
                       {"key":"h/o/r#4","next":{"stage":"later","text":"Someday"}}]}"#,
        )
        .unwrap();
        let [a, b, c, d] = &s.prs[..] else { panic!() };
        assert_eq!((a.stage(), a.verb(), a.since()), (Stage::Hand, "Find a reviewer", None));
        assert_eq!(a.hold.as_ref().and_then(|h| h.lane.as_deref()), Some("Docs"));
        assert_eq!(a.lane.as_deref(), Some("Docs"));
        assert!(a.is_held() && !c.is_held());
        assert_eq!((b.stage(), b.verb()), (Stage::Now, "approved"));
        assert_eq!((c.stage(), c.verb()), (Stage::Wait, "yours to fix"));
        assert_eq!(d.stage(), Stage::Wait);
        let lanes = s.lanes.as_deref().unwrap();
        assert_eq!(lanes.iter().map(|l| l.name.as_str()).collect::<Vec<_>>(), ["Docs", "Proxy"]);
        assert_eq!(lanes[0].hold.as_ref().and_then(|h| h.note.as_deref()), Some("Q1"));
        assert!(s.holds_supported());
        // An older CLI prints no lanes: it knows no holds.
        assert!(!parse_status(r#"{"schema":1,"prs":[{"key":"h/o/r#1"}]}"#).unwrap().holds_supported());
        assert!(parse_status(r#"{"schema":1,"lanes":[]}"#).unwrap().holds_supported());
    }

    #[test]
    fn nulls_read_as_defaults() {
        let s = parse_status(
            r#"{"schema":1,"accounts":null,"prs":[{"key":"h/o/r#1","flags":null,"roles":null,"rounds":[
                {"round":1,"blocking":null}],"loop_check":null,"label":"unknown","draft":null}]}"#,
        )
        .unwrap();
        let pr = &s.prs[0];
        assert!(pr.flags.is_empty() && !pr.draft && pr.loop_check.is_none());
        assert_eq!(pr.label, Label::Unknown);
        assert_eq!(pr.blocking_series(), vec![Blocking::Unknown]);
    }
}
