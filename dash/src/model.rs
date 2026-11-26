//! Types for the JSON that `gh pr-review status --json` and `show <PR> --json` print.
//!
//! The dashboard computes nothing about reviews: labels, flags and turns come from the CLI.
//! Unknown fields are ignored and unknown enum values map to an `Other` variant, so a newer
//! CLI with additive changes still works. A different `schema` major version is refused.

use serde::Deserialize;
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

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Status {
    pub schema: serde_json::Value,
    #[serde(default)]
    pub generated_at: Option<String>,
    #[serde(default)]
    pub accounts: Vec<Account>,
    #[serde(default)]
    pub hidden: Hidden,
    #[serde(default)]
    pub gc_candidates: u32,
    #[serde(default)]
    pub prs: Vec<Pr>,
}

impl Status {
    pub fn find(&self, key: &str) -> Option<&Pr> {
        self.prs.iter().find(|p| p.key == key)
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
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub author: String,
    #[serde(default)]
    pub account: Option<String>,
    #[serde(default)]
    pub roles: Vec<String>,
    #[serde(default)]
    pub draft: bool,
    #[serde(default)]
    pub checks: Option<String>,
    #[serde(default)]
    pub size: Option<Size>,
    #[serde(default)]
    pub created_at: Option<String>,
    #[serde(default)]
    pub updated_at: Option<String>,
    #[serde(default)]
    pub turn: Turn,
    #[serde(default)]
    pub label: Label,
    #[serde(default)]
    pub flags: Vec<String>,
    #[serde(default)]
    pub rounds: Vec<RoundSummary>,
    #[serde(default)]
    pub threads: ThreadCounts,
    #[serde(default)]
    pub restart_of: Option<String>,
    #[serde(default)]
    pub superseded_by: Option<String>,
    #[serde(default)]
    pub worktree: Option<String>,
    #[serde(default)]
    pub shepherd_pending: u32,
    #[serde(default)]
    pub loop_check: Option<LoopCheck>,
}

impl Pr {
    pub fn pr_ref(&self) -> PrRef {
        PrRef::parse(&self.key)
    }

    /// Blocking count per round, `None` for a round without a code review (Rethink) or unknown.
    pub fn blocking_series(&self) -> Vec<Option<u32>> {
        self.rounds.iter().map(RoundSummary::blocking_value).collect()
    }

    pub fn is_superseded(&self) -> bool {
        self.superseded_by.is_some() || self.label == Label::Superseded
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

    /// `repo#number`, as in the list.
    pub fn short(&self) -> String {
        format!("{}#{}", self.repo, self.number)
    }

    /// `owner/repo#number`.
    pub fn full(&self) -> String {
        if self.owner.is_empty() { self.short() } else { format!("{}/{}#{}", self.owner, self.repo, self.number) }
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Size {
    #[serde(default)]
    pub additions: u64,
    #[serde(default)]
    pub deletions: u64,
    #[serde(default)]
    pub files: u64,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Turn {
    #[serde(default)]
    pub who: Who,
    #[serde(default)]
    pub reason: Option<String>,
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

/// A list group, in display order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Group {
    YourTurn,
    WaitingOnAuthor,
    ReadyToMerge,
    Others,
}

impl Group {
    pub const ALL: [Group; 4] = [Group::YourTurn, Group::WaitingOnAuthor, Group::ReadyToMerge, Group::Others];

    pub fn of(who: Who) -> Group {
        match who {
            Who::Me => Group::YourTurn,
            Who::Author => Group::WaitingOnAuthor,
            Who::Merge => Group::ReadyToMerge,
            Who::Others => Group::Others,
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Group::YourTurn => "Your turn",
            Group::WaitingOnAuthor => "Waiting on author",
            Group::ReadyToMerge => "Ready to merge",
            Group::Others => "Others",
        }
    }

    /// The short name used in the header counts.
    pub fn short_title(self) -> &'static str {
        match self {
            Group::ReadyToMerge => "Ready",
            g => g.title(),
        }
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Default, PartialEq, Eq, Hash)]
#[serde(rename_all = "kebab-case")]
pub enum Label {
    Ready,
    Early,
    Converging,
    NitLoop,
    Churning,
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
            Label::New => "New",
            Label::InReview => "In review",
            Label::Stale => "Stale",
            Label::Superseded => "Superseded",
            Label::Other => "Unknown",
        }
    }

    /// Order inside a group: Churning, Nit loop, Converging, Early, Ready, New, then the rest.
    pub fn rank(self) -> u8 {
        match self {
            Label::Churning => 0,
            Label::NitLoop => 1,
            Label::Converging => 2,
            Label::Early => 3,
            Label::Ready => 4,
            Label::New => 5,
            Label::InReview => 6,
            Label::Superseded => 7,
            Label::Stale => 8,
            Label::Other => 9,
        }
    }

    /// The suggested move for a label and its flags (tracking spec, "The loop check").
    pub fn suggestion(self, flags: &[String]) -> Option<&'static str> {
        let has = |f: &str| flags.iter().any(|x| x == f);
        match self {
            Label::Churning if has("approach-stuck") => {
                Some("Settle the approach before the next round: answer the approach questions, or rethink")
            }
            Label::Churning if has("too-big") => Some("Split the PR: each part converges on its own"),
            Label::Churning => {
                Some("Look at what keeps coming back, and decide it with the author before the next round")
            }
            Label::NitLoop => Some("Approve, and file the remaining findings as follow-ups"),
            _ => None,
        }
    }
}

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

impl RoundSummary {
    pub fn is_rethink(&self) -> bool {
        self.approach.as_deref() == Some("rethink")
    }

    pub fn blocking_value(&self) -> Option<u32> {
        if self.is_rethink() { None } else { self.blocking }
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

#[derive(Debug, Clone, Deserialize, Default)]
pub struct LoopCheck {
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default)]
    pub diagnosis: Option<String>,
}

/// `show <PR> --json`: what only the detail pane needs.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct Show {
    pub schema: serde_json::Value,
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub rounds: Vec<RoundRecord>,
    #[serde(default)]
    pub threads: Vec<Thread>,
}

impl Show {
    pub fn latest(&self) -> Option<&RoundRecord> {
        self.rounds.iter().max_by_key(|r| r.round)
    }
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct RoundRecord {
    #[serde(default)]
    pub round: u32,
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub mode: Option<String>,
    #[serde(default)]
    pub reviewer: Option<String>,
    #[serde(default)]
    pub posted_at: Option<String>,
    #[serde(default)]
    pub head_sha: Option<String>,
    #[serde(default)]
    pub commits_since: Option<u32>,
    #[serde(default)]
    pub approach: Option<String>,
    #[serde(default)]
    pub ready: Option<String>,
    #[serde(default)]
    pub decision: Option<String>,
    #[serde(default)]
    pub critical: Option<u32>,
    #[serde(default)]
    pub important: Option<u32>,
    #[serde(default)]
    pub minor: Option<u32>,
    #[serde(default)]
    pub blocking: Option<u32>,
    #[serde(default)]
    pub findings: Vec<Finding>,
    #[serde(default)]
    pub later: Vec<LaterItem>,
    #[serde(default)]
    pub body: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct Finding {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub severity: Severity,
    #[serde(default)]
    pub status: FindingStatus,
    #[serde(default)]
    pub first_round: Option<u32>,
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    #[serde(default)]
    pub title: String,
}

#[derive(Debug, Clone, Deserialize, Default)]
pub struct LaterItem {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub file: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    #[serde(default)]
    pub title: String,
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
    #[serde(default)]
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
        assert_eq!(r.blocking_value(), None);
    }
}
