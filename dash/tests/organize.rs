//! `gh pr-review hold`, `unhold` and `lane` with this binary: the CLI of this repo resolves the PRs and runs
//! `config-edit` on the binary Cargo built for the tests (`GH_PR_REVIEW_DASH`), on a config in a temporary folder. The
//! edits' rules are tested in `src/organize.rs`; this is the path between the two, as a user runs it.
//!
//! It needs bash, jq and the repo around `dash/`. Without them it is skipped, unless
//! `GH_PR_REVIEW_DASH_CONTRACT=require` (CI) makes that a failure, as for the contract test.

use std::path::{Path, PathBuf};
use std::process::Command;

fn repo() -> Option<PathBuf> {
    let required = std::env::var("GH_PR_REVIEW_DASH_CONTRACT").is_ok_and(|v| v == "require");
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..");
    let tools = Command::new("bash").args(["-c", "command -v jq"]).output().is_ok_and(|o| o.status.success());
    if root.join("gh-pr-review").is_file() && tools {
        return Some(root);
    }
    assert!(!required, "the organize test can't run: no gh-pr-review repo around dash/, or no bash or jq");
    eprintln!("skipping the organize test: no gh-pr-review repo around dash/, or no bash or jq");
    None
}

/// `gh pr-review <args>` with this binary and the config in `home`: (status, stdout, stderr).
fn cli(root: &Path, home: &Path, args: &[&str]) -> (i32, String, String) {
    let out = Command::new("bash")
        .arg(root.join("gh-pr-review"))
        .args(args)
        .env("GH_PR_REVIEW_DASH", env!("CARGO_BIN_EXE_gh-pr-review-dash"))
        .env("XDG_CONFIG_HOME", home)
        .env("XDG_STATE_HOME", home.join("state"))
        .env_remove("GH_TOKEN")
        .output()
        .unwrap();
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[test]
fn hold_and_lanes_through_the_cli() {
    let Some(root) = repo() else { return };
    let home = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("organize");
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(home.join("gh-pr-review")).unwrap();
    let config = home.join("gh-pr-review/config.json");
    let head = "{\n  \"roots\": [ \"~/repos\" ],\n  \"ignore\": [\"o/r\"]";
    std::fs::write(&config, format!("{head}\n}}\n")).unwrap();
    let ok = |args: &[&str]| {
        let (rc, out, err) = cli(&root, &home, args);
        assert_eq!(rc, 0, "{args:?}: {err}");
        out
    };

    let out = ok(&["hold", "https://github.com/acme/widgets/pull/813", "--note", "after the migration"]);
    assert_eq!(out, "On hold: github.com/acme/widgets#813\n");
    let out = ok(&["lane", "set", "Storage", "github.com/acme/widgets#813", "GHE.example.com:443/core/api#41"]);
    assert_eq!(
        out,
        "Lane made: Storage\ngithub.com/acme/widgets#813 → Storage\nghe.example.com/core/api#41 → Storage\n"
    );
    let out = ok(&["lane", "set", "Proxy", "https://github.com/acme/widgets/pull/813"]);
    assert_eq!(out, "Lane made: Proxy\ngithub.com/acme/widgets#813: Storage → Proxy\n");
    ok(&["lane", "hold", "storage", "--note", "Q1"]);
    ok(&["lane", "move", "Proxy", "1"]);

    let text = std::fs::read_to_string(&config).unwrap();
    assert!(text.starts_with(&format!("{head},\n  \"hold\": [\n")), "the rest stays as it was:\n{text}");
    let v: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(v["hold"][0]["pr"], "github.com/acme/widgets#813");
    assert_eq!(v["hold"][0]["note"], "after the migration");
    assert_eq!(v["lanes"][0], serde_json::json!({"name": "Proxy", "prs": ["github.com/acme/widgets#813"]}));
    assert_eq!(v["lanes"][1]["prs"], serde_json::json!(["ghe.example.com/core/api#41"]));
    assert_eq!(v["lanes"][1]["hold"]["note"], "Q1");

    // The listings read what the edits wrote.
    let out = ok(&["lane"]);
    assert_eq!(out, "Proxy\n  github.com/acme/widgets#813\nStorage  on hold: Q1\n  ghe.example.com/core/api#41\n");
    let out = ok(&["hold", "--json"]);
    let held: serde_json::Value = serde_json::from_str(&out).unwrap();
    assert_eq!((held["hold"].as_array().unwrap().len(), &held["lanes"][0]["name"]), (1, &serde_json::json!("Storage")));

    let out = ok(&["unhold", "github.com/acme/widgets#813"]);
    assert_eq!(out, "Off hold: github.com/acme/widgets#813\n");
    let (rc, _, err) = cli(&root, &home, &["lane", "delete", "Nope"]);
    assert_eq!((rc, err.as_str()), (1, "Error: no lane \"Nope\"\n"));
    let (rc, _, _) = cli(&root, &home, &["lane", "set", "Storage"]);
    assert_eq!(rc, 2, "a usage error");
}
