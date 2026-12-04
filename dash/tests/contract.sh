#!/usr/bin/env bash
# Writes what the real CLI prints for the dashboard, into <out-dir>: gh pr-review status --json and show <PR> --json,
# run against the stub gh of tests/status.sh and tests/show.sh (tests/lib/status-stub.sh and tests/lib/show-stub.sh,
# which those tests source too, so the samples follow the CLI's tests). tests/contract.rs parses each file with the
# dashboard's model.
#   status.json         three accounts, one failed; my turn, merge, author, others; every label status lists without
#                       --all: Ready, Early, Converging, Nit loop, Churning (a stop), Unknown, New, In review; a Rethink
#                       round, flags; a PR superseded by its restart; hidden bots, stale and ignored; a worktree;
#                       gc_candidates a number
#   status-gc-null.json the same, gc_candidates null (its query failed)
#   status-field-error.json
#                       the same, one field of five PRs null (an error on its path): size counts, a title, a date, draft
#   status-push-before.json, status-push-after.json
#                       a PR approved by another reviewer (merge), my review requested again; then a push, the
#                       request as it was: the same next action, since and turn, another head
#   status-all.json     --all: the stale and ignored PRs listed
#   status-cached.json  --cached: the last result, without a gh call
#   status-cached-all.json
#                       --cached --all: the last result with the stale and ignored PRs (the dashboard's :mute-stale)
#   show.json           a PR with 3 rounds (the tool's, a backfill, a Rethink), an ignored review and 4 threads
#   show-empty.json     a PR without rounds, threads or description
#   inbox.json          shepherd inbox --json: proposals stored as the shepherd stores them (lib/shepherd.sh's
#                       shepherd_store): a loop check, a nudge with a reviewer, follow-ups, none; a rejected one and a
#                       stale one (replaced) left out
#   inbox-empty.json    shepherd inbox --json with no proposal
#   shepherd-state/     the state folder of those proposals: their .md files
#   poll-first.json     poll, two accounts: the first poll (no --since), their ETags
#   poll-changed.json   poll --since those: one account's notifications changed
#   poll-failed.json    poll --since those: one account failed (exit 1), the other unchanged
# Needs bash and jq. Usage: bash dash/tests/contract.sh <out-dir>
# shellcheck disable=SC2016,SC2034,SC2154 # jq in single quotes; the sourced parts use and set variables
set -euo pipefail
[[ $# == 1 ]] || {
	echo "Usage: $0 <out-dir>" >&2
	exit 2
}
mkdir -p "$1"
out_dir=$(cd "$1" && pwd)
root=$(cd "$(dirname "$0")/../.." && pwd)
unset GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN XDG_STATE_HOME GH_PR_REVIEW_STATE
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# ── status --json: the stub gh of tests/status.sh, its test data, setup, status, config and pr_state ──
stub=$work/status
mkdir -p "$stub"
# shellcheck source=/dev/null # tests/lib/status-stub.sh, linted on its own
source "$root/tests/lib/status-stub.sh"
status_stub_init

# A record by hand for the shapes t.jq's marker has not: a Rethink round (no code review) and an unknown count.
cat >>"$stub/t.jq" <<'J'
def rethink: {schema: 1, round: 2, source: "model", code_review: false, approach: "rethink", ready: "no",
	findings: [], counts: {open_blocking: null, critical: null, important: null, minor: null}};
def unknown: marker(null; "no") | .counts = {open_blocking: null, critical: null, important: null, minor: null};
J
setup 'def churning: [round(47; 5; "no"), round(46; 5; "no"), round(45; 5; "no"), round(44; 5; "no")];
	def failing: {commits: {nodes: [{commit: {committedDate: ago(48), statusCheckRollup: {state: "FAILURE"}}}]}};
	[pr(1; failing + {title: "Fix the retry loop"}),
	pr(2; {reviewDecision: "APPROVED", title: "Paginate the audit log",
		reviews: {nodes: [round(24; 0; "yes"), rv("bob"; "APPROVED"; 20)]}}),
	pr(3; bob + {roles: ["reviewer"], title: "Add a CSV export"}),
	pr(4; bob + {roles: ["reviewed"], reviews: {nodes: [round(24; 2; "no")]},
		reviewThreads: {nodes: [{isResolved: false, isOutdated: false}, {isResolved: false, isOutdated: true},
			{isResolved: true, isOutdated: false}]}}),
	pr(5; bob + {roles: ["reviewed"], additions: 900, reviews: {nodes: churning}}),
	pr(6; {reviews: {nodes: [rv("me"; "COMMENTED"; 47) + {body: gen(unknown)}]}}),
	pr(7; {reviews: {nodes: [round(47; 1; "no"), rv("me"; "COMMENTED"; 46) + {body: gen(rethink)}]}}),
	pr(8; {isDraft: true, reviewRequests: {nodes: [{requestedReviewer: {login: "dave"}}]}}),
	pr(9; {repository: {nameWithOwner: "o/tools"}, login: "gm"}),
	pr(10; {login: "alt"}),
	pr(11; {author: {__typename: "Bot", login: "dependabot"}}),
	pr(12; {updatedAt: ago(40 * 24)}),
	pr(13; {repository: {nameWithOwner: "skip/x"}}),
	pr(14; {createdAt: ago(100), title: "Fix the export", reviews: {nodes: [round(24; 3; "no")]}}),
	pr(15; {createdAt: ago(50), title: "Export, again", body: "Replaces #14."}),
	pr(16; bob + {roles: ["reviewed"], reviews: {nodes: [round(47; 5; "no"), round(46; 4; "no"), round(45; 1; "no")]}}),
	pr(17; bob + {roles: ["reviewed"], reviews: {nodes: [round(47; 3; "no"), round(46; 3; "no"), round(45; 3; "no")]}}),
	pr(18; {reviews: {nodes: [rv("bob"; "COMMENTED"; 20)]}})]'
echo '{"hosts": {"ghe.example.com": [{"host": "ghe.example.com", "login": "gm", "state": "success"}],
	"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "alt"}]}}' \
	>"$stub/auth.json"
touch "$stub/notoken.alt"
config '{"ignore": ["skip/*"]}'
rm -rf "$stub/state" "$stub/wt"
pr_state github.com/o/r/1
pr_state github.com/o/r/20
echo '{"github.com/o/r#20": "MERGED"}' >"$stub/states.json"
sample() { # <file> <what>: the last run's output, which must be JSON
	jq -e . <<<"$out" >/dev/null 2>&1 || {
		echo "contract.sh: $2 printed no JSON (exit $rc):" >&2
		cat "$stub/err" >&2
		exit 1
	}
	printf '%s\n' "$out" >"$out_dir/$1"
}
# An account failed: exit 1, and the JSON still printed.
status --json
sample status.json "status --json"
warm=1 status --json --cached
sample status-cached.json "status --json --cached"
status --json --all
sample status-all.json "status --json --all"
# :mute-stale's read: the cache, with the stale and ignored PRs listed.
warm=1 status --json --cached --all
sample status-cached-all.json "status --json --cached --all"
touch "$stub/fail.gc"
status --json
sample status-gc-null.json "status --json (gc query failing)"
# Field errors: GitHub answers one field of a PR null, with an error on its path; status prints the PR with that field
# null, the other PRs whole, and exits 1.
echo '{"P4": "changedFiles", "P3": "additions", "P1": "title", "P2": "createdAt", "P8": "isDraft"}' >"$stub/errors.nodes"
status --json
sample status-field-error.json "status --json (field errors)"
rm "$stub/errors.nodes"
# A push on a standing request: another reviewer approved (merge, no event of mine) and my review is requested again;
# then the head moves on, the request as it was.
push() { # <head> <commit date>: the dates fixed, so that the two runs differ by the head alone
	setup "def asked(\$l; \$at): {createdAt: \$at, requestedReviewer: {login: \$l}};
	[pr(21; bob + {roles: [\"reviewer\", \"reviewed\"], reviewDecision: \"APPROVED\", headRefOid: \"$1\",
		createdAt: \"2026-01-01T00:00:00Z\",
		commits: {nodes: [{commit: {committedDate: \"$2\", statusCheckRollup: {state: \"SUCCESS\"}}}]},
		reviews: {nodes: [round(24; 0; \"yes\") + on(21) + {submittedAt: \"2026-01-03T00:00:00Z\"},
			rv(\"carol\"; \"APPROVED\"; 20) + {submittedAt: \"2026-01-03T01:00:00Z\"}]},
		timelineItems: {nodes: [asked(\"me\"; \"2026-01-04T00:00:00Z\")]}})]"
}
push head21 2026-01-02T00:00:00Z
status --json
sample status-push-before.json "status --json (a request standing)"
push head21b 2026-01-02T12:00:00Z
status --json
sample status-push-after.json "status --json (a push on the request)"

# ── show --json: the stub gh of tests/show.sh, its reviews, threads and compares, and its run ──
stub=$work/show
mkdir -p "$stub"
# shellcheck source=/dev/null # tests/lib/show-stub.sh, linted on its own
source "$root/tests/lib/show-stub.sh"
show_stub_init
run show https://h/o/r/pull/1 --json
sample show.json "show --json"
echo '[{"body": "plain human review", "commit_id": "aaaaaaa1", "submitted_at": "2026-01-01T08:00:00Z",
	"user": {"login": "carol"}}]' >"$stub/reviews.json"
echo '{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":{"body":"","reviewThreads":{"nodes":[]}}}}}' \
	>"$stub/graphql.json"
run show https://h/o/r/pull/2 --json
sample show-empty.json "show --json (no rounds)"

# ── shepherd inbox --json: proposals stored by the shepherd's own code, then the inbox command ──
# The state folder is in <out-dir>: the drafts' texts (md_path) stay for tests/contract.rs to read.
shep=$work/shepherd
stub=$shep
rm -rf "$out_dir/shepherd-state"
mkdir -p "$shep/home" "$shep/config"
shepherd() { # <arg>...: gh-pr-review shepherd <args>, on the shepherd's state folder; out, rc
	out=$(HOME=$shep/home XDG_CONFIG_HOME=$shep/config GH_PR_REVIEW_STATE=$out_dir/shepherd-state \
		bash "$root/gh-pr-review" shepherd "$@" 2>"$shep/err") && rc=0 || rc=$?
}
proposal() { # <N> <action> <hhmmss> [<jq on the proposal>]: stored as shepherd_store stores it
	local p
	p=$(jq -n --argjson n "$1" --arg a "$2" --arg at "2026-11-26T${3:0:2}:${3:2:2}:${3:4:2}Z" '
		{pr: {key: "github.com/o/r#\($n)", url: "https://github.com/o/r/pull/\($n)", title: "PR \($n)",
			host: "github.com", owner: "o", repo: "r", number: $n},
		account: {host: "github.com", user: "me"}, model: "test/model",
		change_key: {head: "head\($n)", rounds: 2, last_human_review: null, label: "churning"},
		why: ["churning"], created_at: $at,
		proposal: ({action: $a, reason: "because \($n)"}
			+ if $a == "issue.follow-ups" then {issue: {title: "Follow-ups for #\($n)", body: "- [ ] F1 a.sh:1 x"}}
			elif $a == "none" then {} else {body: "Hello **\($n)**", reviewers: []} end)}' | jq "${4:-.}")
	HOME=$shep/home XDG_CONFIG_HOME=$shep/config GH_PR_REVIEW_STATE=$out_dir/shepherd-state LIB_DIR="$root/lib" bash -c '
		set -euo pipefail
		for f in "$LIB_DIR"/*.sh; do source "$f"; done
		shepherd_store "$1" "$2" "$3" >/dev/null' _ "$p" "20261126T${3}Z" "261126T$3"
}
shepherd inbox --json
sample inbox-empty.json "shepherd inbox --json (no proposal)"
proposal 1 comment.loop-check 080000
proposal 1 comment.loop-check 091200
proposal 2 comment.nudge 091300 '.proposal.reviewers = ["ann"]'
proposal 3 issue.follow-ups 091400
proposal 4 none 091500
proposal 5 comment.loop-check 091600
shepherd reject r-5-261126T091600 --reason "not now"
[[ $rc == 0 ]] || {
	echo "contract.sh: shepherd reject failed:" >&2
	cat "$shep/err" >&2
	exit 1
}
shepherd inbox --json
sample inbox.json "shepherd inbox --json"

# ── poll: the stub gh of tests/poll.sh ──
stub=$work/poll
mkdir -p "$stub"
# shellcheck source=/dev/null # tests/lib/poll-stub.sh, linted on its own
source "$root/tests/lib/poll-stub.sh"
poll_stub_init
echo '{"hosts": {"github.com": [{"host": "github.com", "login": "me", "active": true}, {"host": "github.com", "login": "alt"}]}}' \
	>"$stub/auth.json"
echo 90 >"$stub/interval.alt"
poll
sample poll-first.json "poll"
etags=$(jq -c .etags <<<"$out")
echo e1 >"$stub/etag.alt"
poll --since "$etags"
sample poll-changed.json "poll --since (changed)"
echo "401 Bad credentials" >"$stub/fail.alt"
poll --since "$(jq -c .etags <<<"$out")"
[[ $rc == 1 ]] || {
	echo "contract.sh: poll with a failed account exited $rc, not 1" >&2
	exit 1
}
sample poll-failed.json "poll --since (an account failed)"
echo "$out_dir"
