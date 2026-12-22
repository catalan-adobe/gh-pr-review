//! The JSON contract against the real CLI: `tests/contract.sh` runs `gh pr-review status --json` and
//! `show <PR> --json` from this repo against the stub gh of the CLI's own tests, and this test reads what they print
//! with the dashboard's model. Every field the dashboard reads must be there, with its meaning; and the fixtures must
//! have the shapes the CLI prints.
//!
//! It needs bash, jq and the repo around `dash/` (the `gh-pr-review` script and its `tests/`). Without them it is
//! skipped, unless `GH_PR_REVIEW_DASH_CONTRACT=require` (CI) makes that a failure.

use gh_pr_review_dash::model::{
    Blocking, Label, Poll, Pr, Show, Status, ThreadState, Who, parse_poll, parse_show, parse_status,
};
use gh_pr_review_dash::turn_reads::{self, TurnReads};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

fn dash_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

/// Checks that the `gh-pr-review` repo and the shell tools needed for a contract test are available; returns `None` to
/// skip unless `GH_PR_REVIEW_DASH_CONTRACT=require` makes missing prerequisites a failure.
fn contract_root(needs_jq: bool) -> Option<PathBuf> {
    let required = std::env::var("GH_PR_REVIEW_DASH_CONTRACT").is_ok_and(|v| v == "require");
    let skip = |why: &str| {
        assert!(!required, "the contract test can't run: {why}");
        eprintln!("skipping the contract test: {why}");
        None
    };
    let root = dash_dir().join("..");
    if !root.join("gh-pr-review").is_file() || !root.join("tests/status.sh").is_file() {
        return skip("the gh-pr-review repo is not around dash/");
    }
    let probe = if needs_jq { "command -v jq" } else { ":" };
    if !Command::new("bash").args(["-c", probe]).output().is_ok_and(|o| o.status.success()) {
        return skip(if needs_jq { "bash or jq is missing" } else { "bash is missing" });
    }
    Some(root)
}

/// The samples' folder, made once per test run; `None` when they can't be made here.
fn samples() -> Option<&'static Path> {
    static DIR: OnceLock<Option<PathBuf>> = OnceLock::new();
    DIR.get_or_init(|| {
        contract_root(true)?;
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("contract");
        let _ = std::fs::remove_dir_all(&dir);
        let out = Command::new("bash").arg(dash_dir().join("tests/contract.sh")).arg(&dir).output().unwrap();
        assert!(
            out.status.success(),
            "tests/contract.sh failed:\n{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        Some(dir)
    })
    .as_deref()
}

fn read(dir: &Path, name: &str) -> String {
    std::fs::read_to_string(dir.join(name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn status(dir: &Path, name: &str) -> Status {
    parse_status(&read(dir, name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn show(dir: &Path, name: &str) -> Show {
    parse_show(&read(dir, name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}

fn pr(s: &Status, n: u32) -> &Pr {
    let key = format!("github.com/o/r#{n}");
    s.find(&key).unwrap_or_else(|| panic!("no {key}"))
}

#[test]
fn status_json_reads_as_the_dashboard_expects() {
    let Some(dir) = samples() else { return };
    let s = status(dir, "status.json");
    assert!(s.generated_at.as_deref().and_then(gh_pr_review_dash::model::parse_time).is_some());
    // It prints the lanes (none here): the dashboard's H writes holds it will list.
    assert!(s.holds_supported());

    // Three accounts; the one that failed (status exits 1) has its error, the others none.
    let accounts: Vec<_> = s.accounts.iter().map(|a| (a.host.as_str(), a.user.as_deref(), a.ok)).collect();
    assert_eq!(
        accounts,
        [("ghe.example.com", Some("gm"), true), ("github.com", Some("me"), true), ("github.com", Some("alt"), false)]
    );
    assert!(s.accounts[2].error.as_deref().is_some_and(|e| e.contains("alt")));
    assert!(s.accounts[..2].iter().all(|a| a.error.is_none()));

    assert_eq!((s.hidden.bots, s.hidden.stale, s.hidden.ignored), (1, 1, 1));
    assert_eq!(s.gc_candidates, Some(1));
    // gc_candidates null (its query failed): unknown, not 0.
    assert_eq!(status(dir, "status-gc-null.json").gc_candidates, None);

    // A field GitHub answered with an error is null in that PR only: every PR is read, the null counts unknown.
    let partial = status(dir, "status-field-error.json");
    assert_eq!(partial.prs.len(), s.prs.len());
    let size = |n| pr(&partial, n).size.as_ref().map(|z| (z.additions, z.deletions, z.files));
    assert_eq!(size(4), Some((Some(10), Some(2), None)));
    assert_eq!(size(3), Some((None, Some(2), Some(3))));
    assert_eq!(size(5), Some((Some(900), Some(2), Some(3))));
    assert_eq!(pr(&partial, 1).title, "");
    assert!(pr(&partial, 2).created_at.is_none() && !pr(&partial, 8).draft);
    // The account whose query had the errors is marked failed, with them; its PRs are listed all the same.
    let me = partial.accounts.iter().find(|a| a.user.as_deref() == Some("me")).unwrap();
    assert!(!me.ok && me.error.as_deref().is_some_and(|e| e.contains("Something went wrong")));

    // Every field of a PR.
    for p in &s.prs {
        assert!(p.key.contains('#') && !p.url.is_empty() && !p.title.is_empty() && !p.author.is_empty(), "{}", p.key);
        assert!(p.account.is_some() && !p.roles.is_empty() && p.checks.is_some(), "{}", p.key);
        assert!(p.size.as_ref().is_some_and(|z| z.files > Some(0) && z.additions > Some(0)), "{}", p.key);
        assert!(p.created_at.is_some() && p.updated_at.is_some(), "{}", p.key);
        assert!(p.turn.reason.as_deref().is_some_and(|r| !r.is_empty()), "{}", p.key);
        assert_ne!(p.label, Label::Other, "{}", p.key);
        assert_eq!(p.loop_check.is_some(), !p.rounds.is_empty(), "{}", p.key);
    }
    let gm = s.find("ghe.example.com/o/tools#9").expect("the other host's PR");
    assert_eq!(gm.account.as_deref(), Some("gm"));
    assert_eq!(gm.pr_ref().short(), "tools#9");

    // Whose turn and the labels, as the list groups and orders them.
    let turn = |n| (pr(&s, n).turn.who, pr(&s, n).label);
    assert_eq!(turn(1), (Who::Me, Label::New));
    assert_eq!(pr(&s, 1).checks.as_deref(), Some("failure"));
    assert!(pr(&s, 1).worktree.as_deref().is_some_and(|w| w.ends_with("github.com/o/r/1")));
    assert_eq!(turn(2), (Who::Merge, Label::Ready));
    assert_eq!((turn(3), pr(&s, 3).roles.as_slice()), ((Who::Me, Label::New), ["reviewer".to_string()].as_slice()));
    assert_eq!(turn(4), (Who::Author, Label::Early));
    assert_eq!(turn(5), (Who::Author, Label::Churning));
    assert_eq!(turn(6).1, Label::Unknown);
    assert_eq!(turn(8), (Who::Others, Label::New));
    // The other loop labels, from rounds of the stub's reviews: blocking 5, 4, 1 converges; 3, 3, 3 is a nit loop (a
    // warn); a PR another user reviewed without rounds is in review.
    assert_eq!(turn(16), (Who::Author, Label::Converging));
    assert_eq!(turn(17), (Who::Author, Label::NitLoop));
    assert_eq!(
        pr(&s, 17)
            .loop_check
            .as_ref()
            .and_then(|c| c.suggestion.as_deref())
            .map(|s| s.starts_with("File the remaining findings")),
        Some(true)
    );
    assert_eq!(pr(&s, 18).label, Label::InReview);
    assert!(pr(&s, 8).draft);

    let t = &pr(&s, 4).threads;
    assert_eq!((t.open, t.outdated_unresolved, t.resolved), (1, 1, 1));

    // Round summaries: counts, a Rethink round (a gap) and an unknown count (`?`, never 0).
    let r = &pr(&s, 4).rounds[0];
    assert_eq!((r.round, r.critical, r.important, r.minor, r.blocking), (1, Some(0), Some(2), Some(0), Some(2)));
    assert!(r.at.is_some() && r.head.is_some() && r.approach.is_some() && r.ready.is_some() && r.source.is_some());
    assert_eq!(pr(&s, 7).blocking_series(), [Blocking::Count(1), Blocking::NoReview]);
    assert_eq!(pr(&s, 6).blocking_series(), [Blocking::Unknown]);

    // #15 restarts #14 ("Replaces #14."): #14 keeps its own label and rounds, and is dim with `→ #15`.
    let (old, new) = (pr(&s, 14), pr(&s, 15));
    assert_eq!((old.superseded_by.as_deref(), old.restart_of.as_deref()), (Some(new.key.as_str()), None));
    assert_eq!((new.restart_of.as_deref(), new.superseded_by.as_deref()), (Some(old.key.as_str()), None));
    assert_eq!((old.label, old.rounds.len()), (Label::Early, 1));
    assert!(old.is_superseded() && !new.is_superseded());
    assert!(s.prs.iter().filter(|p| p.key != old.key && p.key != new.key).all(|p| p.superseded_by.is_none()));

    // The loop check of a churning PR: a stop, its flags and suggestion.
    let c = pr(&s, 5).loop_check.as_ref().unwrap();
    assert_eq!((c.label, c.decision.as_deref(), c.next_round), (Some(Label::Churning), Some("stop"), Some(5)));
    assert_eq!(c.flags, ["too-big"]);
    assert_eq!(pr(&s, 5).flags, ["too-big"]);
    assert!(c.reason.is_some() && c.suggestion.is_some());
    assert_eq!(c.series, [Some(5); 4]);
    assert_eq!(c.labels.len(), 4);

    // --all lists the stale and ignored PRs; --cached prints the last run's result.
    let all = status(dir, "status-all.json");
    assert_eq!(pr(&all, 12).label, Label::Stale);
    assert!(all.find("github.com/skip/x#13").is_some_and(|p| p.flags == ["ignored"]));
    assert_eq!((all.hidden.bots, all.hidden.stale, all.hidden.ignored), (0, 0, 0));
    let cached = status(dir, "status-cached.json");
    assert_eq!(cached.generated_at, s.generated_at);
    assert_eq!(cached.prs.len(), s.prs.len());
    // --cached --all (:mute-stale's read): the cache, with the stale PR (mine: in "Your stale PRs") and the ignored one
    // (left out of the checklist).
    let cached_all = status(dir, "status-cached-all.json");
    assert_eq!(cached_all.prs.len(), all.prs.len());
    assert_eq!((cached_all.hidden.bots, cached_all.hidden.stale, cached_all.hidden.ignored), (0, 0, 0));
    let now = gh_pr_review_dash::model::parse_time(cached_all.generated_at.as_deref().unwrap()).unwrap();
    let rows = gh_pr_review_dash::mute_stale::stale_rows(&cached_all, now);
    let keys: Vec<(&str, _)> = rows.iter().map(|r| (r.key.as_str(), r.group)).collect();
    assert_eq!(keys, [("github.com/o/r#12", gh_pr_review_dash::mute_stale::StaleGroup::Yours)]);
    assert!(rows[0].checked && rows[0].days.is_some_and(|d| d >= 40));
}

/// A push on a standing request, as the CLI prints it: another reviewer approved (merge, no event of mine), my review
/// requested again; then the head moves on, the request as it was. Opened before the push, the PR is unread after it.
#[test]
fn a_push_on_a_standing_request_brings_the_dot_back() {
    let Some(dir) = samples() else { return };
    let (before, after) = (status(dir, "status-push-before.json"), status(dir, "status-push-after.json"));
    let (b, a) = (pr(&before, 21), pr(&after, 21));
    assert_eq!((b.turn.who, a.turn.who, b.turn.event.as_deref()), (Who::Merge, Who::Merge, None));
    assert_eq!((b.stage(), b.since(), b.verb()), (a.stage(), a.since(), a.verb()), "the same next action");
    assert_eq!((b.head.as_deref(), a.head.as_deref()), (Some("head21"), Some("head21b")));

    let mut reads = TurnReads::new(Some(Default::default()));
    reads.observe(&before);
    assert!(reads.unread(b));
    reads.mark(b, &turn_reads::event(b).unwrap());
    assert!(!reads.unread(b));
    reads.observe(&after);
    assert!(reads.unread(a));
}

/// The labels the real CLI prints, over the samples, are the ones dash/README.md documents for `prs[].label`: every
/// one comes from a real run, none is undocumented.
#[test]
fn every_documented_label_comes_from_the_cli() {
    let Some(dir) = samples() else { return };
    let mut emitted = BTreeSet::new();
    for f in json_files(dir, "status") {
        let v: Value = serde_json::from_str(&std::fs::read_to_string(&f).unwrap()).unwrap();
        for p in v["prs"].as_array().unwrap() {
            emitted.insert(p["label"].as_str().unwrap_or_else(|| panic!("{}: {p}", f.display())).to_string());
        }
    }
    let readme = std::fs::read_to_string(dash_dir().join("README.md")).unwrap();
    let row = readme.lines().find(|l| l.starts_with("| `label` |")).expect("the README's label row");
    let cell = row.split('|').nth(2).unwrap();
    let documented: BTreeSet<String> =
        cell.split('`').skip(1).step_by(2).filter(|w| !w.starts_with("--")).map(str::to_string).collect();
    assert_eq!(emitted, documented);
    // Each reads as its own label, none as Other.
    for name in &emitted {
        let label: Label = serde_json::from_value(Value::String(name.clone())).unwrap();
        assert_ne!(label, Label::Other, "{name}");
    }
}

#[test]
fn show_json_reads_as_the_dashboard_expects() {
    let Some(dir) = samples() else { return };
    let s = show(dir, "show.json");
    assert_eq!(s.key, "h/O/r#1");
    assert_eq!(s.description.as_deref(), Some("The PR."));

    let [r1, r2, r3] = &s.rounds[..] else { panic!("{} rounds", s.rounds.len()) };
    // The round the tool wrote: every field the Rounds and Findings tabs and the round's facts read.
    assert_eq!((r1.round, r1.source.as_deref(), r1.mode.as_deref()), (1, Some("model"), Some("full")));
    assert!(r1.mode_reason.is_some() && r1.reviewer.is_some() && r1.posted_at.is_some() && r1.head_sha.is_some());
    assert_eq!(r1.model.as_deref(), Some("Gemini Neon"));
    assert!(r1.review_id.is_some() && r1.last_ids.is_some());
    assert_eq!((r1.approach.as_deref(), r1.ready.as_deref()), (Some("sound"), Some("no")));
    assert!(!r1.ready_overridden && !r1.forced && r1.is_code_review() && r1.has_findings_list());
    assert_eq!(r1.blocking(), Blocking::Count(1));
    assert_eq!((r1.counts.important, r1.counts.new, r1.counts.unverified), (Some(1), Some(1), Some(0)));
    let f = &r1.findings()[0];
    assert_eq!(
        (f.id.as_deref(), f.file.as_deref(), f.line, f.first_round),
        (Some("F1"), Some("a.js"), Some(1), Some(1))
    );
    assert!(f.title.is_some());
    let l = r1.loop_state.as_ref().unwrap();
    assert_eq!((l.label, l.decision.as_deref()), (Some(Label::Early), Some("run")));
    // The posted review without the tool's marker lines.
    let body = r1.body.as_deref().unwrap();
    assert!(body.starts_with("### Approach") && !body.contains("<!-- gh-pr-review generated"));
    // Commits since the previous round: nothing to count for round 1, 2, then unknown after a force-push.
    assert_eq!([r1.commits_since, r2.commits_since, r3.commits_since], [None, Some(2), None]);
    // A backfill and a Rethink round (no code review: a gap, no counts).
    assert_eq!(r2.source.as_deref(), Some("backfill"));
    assert_eq!(r3.blocking(), Blocking::NoReview);
    assert_eq!(s.latest_code_review().map(|r| r.round), Some(2));

    let d = s.decision.as_ref().unwrap();
    assert_eq!((d.label, d.next_round, d.decision.as_deref()), (Some(Label::Early), Some(4), Some("nothing-new")));
    assert_eq!(d.labels, [Label::Early, Label::Early, Label::Other]);
    assert_eq!(d.series, [Some(1), Some(1), None]);
    assert_eq!(s.label_of(1), Some(Label::Early));
    assert_eq!(s.label_of(3), None);

    let ignored: Vec<_> = s.ignored.iter().map(|i| (i.login.as_deref(), i.association.as_deref())).collect();
    assert_eq!(ignored, [(Some("eve"), Some("NONE"))]);

    let threads: Vec<_> = s.threads.iter().map(|t| (t.path.as_deref(), t.line, t.state, t.author.as_deref())).collect();
    assert_eq!(
        threads,
        [
            (Some("a.js"), Some(5), ThreadState::Open, Some("bob")),
            (Some("b.js"), Some(7), ThreadState::Outdated, Some("carol")),
            (Some("c.js"), Some(9), ThreadState::Resolved, Some("bob")),
            (Some("d.js"), Some(11), ThreadState::Open, None),
        ]
    );
    assert_eq!(s.threads[0].comments, Some(2));
    assert_eq!(s.threads[0].body.as_deref(), Some("Why?"));

    // A PR without rounds: no description, the decision for round 1 without a label.
    let e = show(dir, "show-empty.json");
    assert!(e.rounds.is_empty() && e.threads.is_empty() && e.ignored.is_empty() && e.description.is_none());
    let d = e.decision.as_ref().unwrap();
    assert_eq!((d.label, d.next_round), (None, Some(1)));
}

/// Each object's keys, by path (`prs.[].rounds.[]`).
fn object_keys(v: &Value, path: &str, out: &mut BTreeMap<String, Vec<BTreeSet<String>>>) {
    match v {
        Value::Object(m) => {
            out.entry(path.to_string()).or_default().push(m.keys().cloned().collect());
            for (k, v) in m {
                object_keys(v, &format!("{path}.{k}"), out);
            }
        }
        Value::Array(a) => a.iter().for_each(|v| object_keys(v, &format!("{path}.[]"), out)),
        _ => {}
    }
}

fn keys_of(files: &[PathBuf]) -> BTreeMap<String, Vec<BTreeSet<String>>> {
    let mut out = BTreeMap::new();
    for f in files {
        let v: Value = serde_json::from_str(&std::fs::read_to_string(f).unwrap()).unwrap();
        object_keys(&v, "", &mut out);
    }
    out
}

/// The fixtures' objects have the keys the CLI's have: none it never prints, none it always prints missing. Record
/// shapes the stub's rounds don't make are allowed: a dropped findings list, an unverified finding, a finding without a
/// title.
fn assert_same_keys(real: &[PathBuf], fixtures: &[PathBuf], may_add: &[&str], may_miss: &[&str]) {
    let real = keys_of(real);
    for (path, objects) in keys_of(fixtures) {
        let Some(seen) = real.get(&path) else { continue };
        let any: BTreeSet<String> = seen.iter().flatten().cloned().collect();
        let all = seen.iter().skip(1).fold(seen[0].clone(), |acc, k| &acc & k);
        for keys in objects {
            let extra: Vec<_> =
                keys.difference(&any).filter(|k| !may_add.contains(&format!("{path}.{k}").as_str())).collect();
            let missing: Vec<_> =
                all.difference(&keys).filter(|k| !may_miss.contains(&format!("{path}.{k}").as_str())).collect();
            assert!(extra.is_empty() && missing.is_empty(), "fixture {path}: extra {extra:?}, missing {missing:?}");
        }
    }
}

fn json_files(dir: &Path, prefix: &str) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "json"))
        .filter(|p| p.file_name().unwrap().to_string_lossy().starts_with(prefix))
        .collect();
    files.sort();
    files
}

/// The fixtures' heads agree with their loop checks as the CLI decides them (`lib/loop.jq`): `nothing-new` when the
/// head is the last round's (its short `head` a prefix of the PR's), another decision when it isn't.
#[test]
fn fixtures_heads_agree_with_nothing_new() {
    for name in ["status.json", "stale/status.json"] {
        let s = parse_status(&std::fs::read_to_string(dash_dir().join("tests/fixtures").join(name)).unwrap()).unwrap();
        for p in &s.prs {
            let (Some(check), Some(last)) = (&p.loop_check, p.rounds.last()) else { continue };
            let (Some(head), Some(reviewed)) = (p.head.as_deref(), last.head.as_deref()) else { continue };
            let nothing_new = check.decision.as_deref() == Some("nothing-new");
            assert_eq!(head.starts_with(reviewed), nothing_new, "{name}: {} head {head}, round {reviewed}", p.key);
        }
    }
}

#[test]
fn fixtures_have_the_shapes_the_cli_prints() {
    let Some(dir) = samples() else { return };
    let fixtures = dash_dir().join("tests/fixtures");
    assert_same_keys(&json_files(dir, "status"), &[fixtures.join("status.json")], &[], &[]);
    assert_same_keys(
        &json_files(dir, "show"),
        &json_files(&fixtures.join("show"), ""),
        &[".rounds.[].findings_dropped", ".rounds.[].findings.[].unverified"],
        &[".rounds.[].findings", ".rounds.[].later", ".rounds.[].findings.[].title"],
    );
    assert_same_keys(&json_files(dir, "inbox"), &[fixtures.join("inbox.json")], &[], &[]);
}

/// `shepherd inbox --json`, from proposals the shepherd's own code stored: the pending ones, newest first, each with
/// what the Inbox view shows (PR, action, reason, age, account), the catalog's risk, the revision approve checks, and
/// the preview: each text it posts, exactly (the `.md` `md_path` names, the marker with its id last), in order, a
/// follow-ups issue then the PR comment that links it. A rejected or replaced proposal is not in it; `none` posts
/// nothing.
#[test]
fn the_inbox_reads_as_the_dashboard_expects() {
    use gh_pr_review_dash::model::{ISSUE_URL, Risk, parse_inbox};
    let Some(dir) = samples() else { return };
    let empty = parse_inbox(&read(dir, "inbox-empty.json")).unwrap();
    assert!(empty.pending().is_empty() && empty.generated_at.is_some());
    let inbox = parse_inbox(&read(dir, "inbox.json")).unwrap();
    let ids: Vec<&str> = inbox.pending().iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, ["r-4-261126T091500", "r-3-261126T091400", "r-2-261126T091300", "r-1-261126T091200"]);
    assert_eq!(inbox.proposals.len(), 4, "only the pending ones");
    for p in inbox.pending() {
        let n = p.pr_ref().number;
        assert_eq!(
            (p.key.as_str(), p.url.as_str()),
            (&*format!("github.com/o/r#{n}"), &*format!("https://github.com/o/r/pull/{n}"))
        );
        assert_eq!((p.title.as_str(), p.reason.as_str()), (&*format!("PR {n}"), &*format!("because {n}")));
        let a = p.account.as_ref().unwrap();
        assert_eq!((a.host.as_str(), a.user.as_str()), ("github.com", "me"));
        assert!(p.created_at.as_deref().and_then(gh_pr_review_dash::model::parse_time).is_some());
        assert!(p.is_pending() && p.json_path.as_deref().is_some_and(|j| j.ends_with(".json")));
        assert_eq!(p.model.as_deref(), Some("test/model"));
        match p.md_path.as_deref() {
            None => assert_eq!(p.action, "none"),
            Some(md) => {
                let text = std::fs::read_to_string(md).unwrap();
                assert!(text.ends_with(&format!("<!-- gh-pr-review shepherd id={} -->\n", p.id)), "{text}");
                assert!(text.contains("*Drafted by gh pr-review shepherd"));
                // The .md is the first text approving it posts.
                let first = p.preview.as_ref().unwrap()[0].body.as_deref().unwrap();
                assert_eq!(first, text.trim_end_matches('\n'), "{}", p.id);
            }
        }
        let revision = p.revision.as_deref().unwrap();
        assert!(revision.len() == 64 && revision.chars().all(|c| c.is_ascii_hexdigit()), "{revision}");
        assert!(p.approvable(), "{}", p.id);
        for step in p.preview.as_ref().unwrap().iter().filter_map(|s| s.body.as_deref()) {
            assert!(step.ends_with(&format!("<!-- gh-pr-review shepherd id={} -->", p.id)), "{step}");
        }
    }
    let by = |action: &str| inbox.pending().into_iter().find(|p| p.action == action).unwrap();
    assert_eq!(by("comment.nudge").reviewers, ["ann"]);
    assert_eq!(by("issue.follow-ups").issue_title.as_deref(), Some("Follow-ups for #3"));
    // The PR's follow-up issue's marker first (lib/followups.sh: a review's post writes the same issue), then the items.
    assert!(
        std::fs::read_to_string(by("issue.follow-ups").md_path.as_deref().unwrap())
            .unwrap()
            .starts_with("<!-- gh-pr-review:follow-ups github.com/o/r#3 -->\n- [ ] F1")
    );
    assert!(by("comment.loop-check").issue_title.is_none());
    // The catalog's risks, exactly: Approve the default for each.
    let risks: Vec<(&str, Risk)> = inbox.pending().iter().map(|p| (p.action.as_str(), p.risk())).collect();
    assert_eq!(
        risks,
        [
            ("none", Risk::None),
            ("issue.follow-ups", Risk::Low),
            ("comment.nudge", Risk::Low),
            ("comment.loop-check", Risk::Low)
        ]
    );
    assert!(inbox.pending().iter().all(|p| p.risk().approve_by_default()));
    // The steps of each.
    let steps = |action: &str| -> Vec<(String, String)> {
        by(action).preview.as_ref().unwrap().iter().map(|s| (s.kind.clone(), s.target.clone())).collect()
    };
    let step = |k: &str, t: &str| (k.to_string(), t.to_string());
    assert_eq!(steps("comment.loop-check"), [step("comment", "github.com/o/r#1")]);
    assert_eq!(
        steps("comment.nudge"),
        [step("comment", "github.com/o/r#2"), step("review-request", "github.com/o/r#2")]
    );
    assert_eq!(by("comment.nudge").preview.as_ref().unwrap()[1].reviewers, ["ann"]);
    assert_eq!(steps("issue.follow-ups"), [step("issue", "github.com/o/r"), step("comment", "github.com/o/r#3")]);
    let follow_ups = by("issue.follow-ups").preview.clone().unwrap();
    assert_eq!(follow_ups[0].title.as_deref(), Some("Follow-ups for #3"));
    let link = follow_ups[1].body.as_deref().unwrap();
    assert!(
        link.contains(ISSUE_URL)
            && link.contains(
                "*Drafted by gh pr-review shepherd · Prepared with AI assistance · approved by a person before posting*"
            )
            && !link.contains("test/model"),
        "{link}"
    );
    assert!(by("none").preview.as_ref().unwrap().is_empty());
}

/// The dashboard finds the CLI's state folder (for `<state>/jobs/`) by the CLI's own rule: `state_root` and
/// `state_root_pin` of `lib/state.sh`, run here with the same environments.
#[test]
fn the_state_root_is_the_clis() {
    let root = dash_dir().join("..");
    if !root.join("lib/state.sh").is_file() {
        let required = std::env::var("GH_PR_REVIEW_DASH_CONTRACT").is_ok_and(|v| v == "require");
        assert!(!required, "the contract test can't run: the gh-pr-review repo is not around dash/");
        eprintln!("skipping: the gh-pr-review repo is not around dash/");
        return;
    }
    let cwd = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let cases: [(Option<&str>, Option<&str>); 7] = [
        (None, None),
        (Some(""), Some("")),
        (None, Some("/x/state")),
        (None, Some("relative")),
        (Some("/abs/state"), Some("/x")),
        (Some("./rel/state"), None),
        (Some("."), None),
    ];
    for (state, xdg) in cases {
        let mut cmd = Command::new("bash");
        cmd.current_dir(&cwd)
            .arg("-c")
            .arg(r#"set -euo pipefail; source "$1/lib/state.sh"; state_root_pin; state_root"#)
            .arg("bash")
            .arg(&root)
            .env("HOME", "/home/me")
            .env_remove("GH_PR_REVIEW_STATE")
            .env_remove("XDG_STATE_HOME");
        if let Some(s) = state {
            cmd.env("GH_PR_REVIEW_STATE", s);
        }
        if let Some(x) = xdg {
            cmd.env("XDG_STATE_HOME", x);
        }
        let out = cmd.output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let cli = String::from_utf8(out.stdout).unwrap().trim_end().to_string();
        let cwd = std::fs::canonicalize(&cwd).unwrap();
        let ours = gh_pr_review_dash::launcher::state_root_from(
            state.map(std::ffi::OsStr::new),
            xdg.map(std::ffi::OsStr::new),
            Some(std::ffi::OsStr::new("/home/me")),
            &cwd,
        )
        .unwrap();
        assert_eq!(PathBuf::from(cli), ours, "GH_PR_REVIEW_STATE={state:?} XDG_STATE_HOME={xdg:?}");
    }
}

/// `a` writes its brief in the PR's folder, which the dashboard names as `pr_state_dir` of `lib/state.sh` does.
#[test]
fn the_prs_folder_is_the_clis() {
    let root = dash_dir().join("..");
    if !root.join("lib/state.sh").is_file() {
        let required = std::env::var("GH_PR_REVIEW_DASH_CONTRACT").is_ok_and(|v| v == "require");
        assert!(!required, "the contract test can't run: the gh-pr-review repo is not around dash/");
        eprintln!("skipping: the gh-pr-review repo is not around dash/");
        return;
    }
    for (host, owner, repo, n) in
        [("github.com", "acme", "widgets", "813"), ("GHE.local:8443", "Acme", ".github", "2"), ("h", "O", "R.x", "7")]
    {
        let out = Command::new("bash")
            .arg("-c")
            .arg(r#"set -euo pipefail; source "$1/lib/state.sh"; pr_state_dir "$2" "$3" "$4" "$5""#)
            .arg("bash")
            .arg(&root)
            .args([host, owner, repo, n])
            .env("GH_PR_REVIEW_STATE", "/s")
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let cli = String::from_utf8(out.stdout).unwrap().trim_end().to_string();
        let ours = gh_pr_review_dash::actions::pr_state_dir(Path::new("/s"), &format!("{host}/{owner}/{repo}#{n}"));
        assert_eq!(ours.unwrap(), PathBuf::from(cli), "{host}/{owner}/{repo}#{n}");
    }
}

/// The dashboard shows the model a round runs with when `dash.model` is not set: what the CLI's `--default-model`
/// prints, read as `cli::parse_default_model` reads it. Without `GH_PR_REVIEW_MODEL`, the CLI's own (a
/// `<provider>/<model>`, as the fixture's); with it, that one. No gh call: a `PATH` without gh.
#[test]
fn the_default_model_is_the_clis() {
    let root = dash_dir().join("..");
    if !root.join("gh-pr-review").is_file() {
        let required = std::env::var("GH_PR_REVIEW_DASH_CONTRACT").is_ok_and(|v| v == "require");
        assert!(!required, "the contract test can't run: the gh-pr-review repo is not around dash/");
        eprintln!("skipping: the gh-pr-review repo is not around dash/");
        return;
    }
    let run = |model: Option<&str>| {
        let mut cmd = Command::new("bash");
        cmd.arg(root.join("gh-pr-review")).arg("--default-model").env("PATH", "/usr/bin:/bin");
        match model {
            Some(m) => cmd.env("GH_PR_REVIEW_MODEL", m),
            None => cmd.env_remove("GH_PR_REVIEW_MODEL"),
        };
        let out = cmd.output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        gh_pr_review_dash::cli::parse_default_model(&String::from_utf8(out.stdout).unwrap()).unwrap()
    };
    let builtin = run(None);
    assert!(gh_pr_review_dash::config::valid_model(&builtin), "{builtin}");
    let fixture =
        gh_pr_review_dash::cli::parse_default_model(&read(&dash_dir().join("tests/fixtures"), "default-model.txt"))
            .unwrap();
    assert!(gh_pr_review_dash::config::valid_model(&fixture), "{fixture}");
    assert_eq!(run(Some("openrouter/anthropic/claude")), "openrouter/anthropic/claude");
}

fn poll(dir: &Path, name: &str) -> Poll {
    parse_poll(&read(dir, name)).unwrap_or_else(|e| panic!("{name}: {e}"))
}

/// `poll`: the first gives each account's ETag and no change; the next, with those, says what changed; a failed
/// account is in the accounts with its error, and keeps its ETag.
#[test]
fn poll_json_reads_as_the_dashboard_expects() {
    let Some(dir) = samples() else { return };
    let accounts = |p: &Poll| p.accounts.iter().map(|a| (a.user.clone().unwrap(), a.ok)).collect::<Vec<_>>();
    let first = poll(dir, "poll-first.json");
    assert!(!first.changed);
    assert_eq!(first.interval, Some(90), "the longest X-Poll-Interval");
    assert_eq!(first.etags.keys().collect::<Vec<_>>(), ["github.com alt", "github.com me"]);
    assert_eq!(accounts(&first), [("me".to_string(), true), ("alt".to_string(), true)]);

    let changed = poll(dir, "poll-changed.json");
    assert!(changed.changed);
    assert_ne!(changed.etags["github.com alt"], first.etags["github.com alt"]);
    assert_eq!(changed.etags["github.com me"], first.etags["github.com me"]);

    let failed = poll(dir, "poll-failed.json");
    assert!(!failed.changed);
    assert_eq!(accounts(&failed), [("me".to_string(), true), ("alt".to_string(), false)]);
    assert_eq!(failed.accounts[1].error.as_deref(), Some("Bad credentials (HTTP 401)"));
    assert_eq!(failed.etags, changed.etags, "the failed account keeps its ETag");
}

/// An external CLI job written by `lib/jobs.sh` (`job_start`, `job_log`, `job_mark_preview`, `job_finish`) reads back
/// through `launcher::Store`, and `job_proc_id` matches `launcher::identify` for the same process.
#[test]
fn external_job_record_and_proc_id_match_launcher() {
    let Some(root) = contract_root(true) else { return };
    let my_pid = std::process::id();
    let ours = gh_pr_review_dash::launcher::identify(my_pid).unwrap().expect("current process");
    let proc_out = Command::new("bash")
        .arg("-c")
        .arg(r#"set -euo pipefail; source "$1/lib/state.sh"; source "$1/lib/jobs.sh"; job_proc_id "$2""#)
        .arg("bash")
        .arg(&root)
        .arg(my_pid.to_string())
        .output()
        .unwrap();
    assert!(proc_out.status.success(), "{}", String::from_utf8_lossy(&proc_out.stderr));
    let line = String::from_utf8(proc_out.stdout).unwrap();
    let (pgid, start) = line.trim_end_matches('\n').split_once('\t').expect("pgid<TAB>lstart");
    assert_eq!(pgid.parse::<u32>().unwrap(), ours.pgid);
    assert_eq!(start, ours.start);

    let tmp = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("contract-jobs-{my_pid}"));
    let _ = std::fs::remove_dir_all(&tmp);
    let out = Command::new("bash")
        .arg("-c")
        .arg(
            r#"set -euo pipefail
            source "$1/lib/state.sh"
            source "$1/lib/jobs.sh"
            job_start preview "github.com/o/r#42" "https://github.com/o/r/pull/42" "me" "$2/pr" \
                gh pr-review "https://github.com/o/r/pull/42" --no-post -y
            job_log "Running code review..."
            job_mark_preview
            id=$EXTERNAL_JOB_ID
            job_finish 0 "$2/pr/preview-job-$id" false false
            printf '%s\n' "$id""#,
        )
        .arg("bash")
        .arg(&root)
        .arg(&tmp)
        .env("GH_PR_REVIEW_STATE", &tmp)
        .env_remove("GH_PR_REVIEW_JOB_ID")
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let id = String::from_utf8(out.stdout).unwrap().trim().to_string();
    let store = gh_pr_review_dash::launcher::Store::open(tmp.join("jobs")).unwrap();
    let records = store.records();
    assert_eq!(records.len(), 1);
    let r = &records[0];
    assert_eq!(r.id, id);
    assert_eq!(r.kind, gh_pr_review_dash::jobs::JobKind::Preview);
    assert_eq!(r.pr, "github.com/o/r#42");
    assert_eq!(r.url, "https://github.com/o/r/pull/42");
    assert_eq!(r.account.as_deref(), Some("me"));
    assert_eq!(r.login.as_deref(), Some("me"));
    assert!(r.external);
    assert!(r.has_preview);
    assert!(!r.notified);
    assert!(r.proc_start.is_some());
    assert_eq!(r.argv, ["gh", "pr-review", "https://github.com/o/r/pull/42", "--no-post", "-y"]);
    assert_eq!(store.exit(&id).unwrap().0.trim(), "0");
    assert!(store.log_tail(&id, 4096).contains("Running code review..."));
    let _ = std::fs::remove_dir_all(&tmp);
}
