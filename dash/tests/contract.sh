#!/usr/bin/env bash
# Writes what the real CLI prints for the dashboard, into <out-dir>: gh pr-review status --json and show <PR> --json,
# run against the stub gh of tests/status.sh and tests/show.sh (their stubs and test data, read from those files, so
# the samples follow the CLI's tests). tests/contract.rs parses each file with the dashboard's model.
#   status.json         three accounts, one failed; my turn, merge, author, others; Churning (a stop), Early, Unknown,
#                       a Rethink round, flags; a PR superseded by its restart; hidden bots, stale and ignored; a
#                       worktree; gc_candidates a number
#   status-gc-null.json the same, gc_candidates null (its query failed)
#   status-all.json     --all: the stale and ignored PRs listed
#   status-cached.json  --cached: the last result, without a gh call
#   show.json           a PR with 3 rounds (the tool's, a backfill, a Rethink), an ignored review and 4 threads
#   show-empty.json     a PR without rounds, threads or description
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

# Prints the lines of <file> from the first one that starts with <start> to the one before the next that starts with
# <end>; with <end> "}", to that line (a function's end). Fails when there is no such part.
part() { # <file> <start> <end>
	awk -v s="$2" -v e="$3" '
		!on && index($0, s) == 1 { on = 1 }
		on && (e == "}" ? $0 == e : index($0, e) == 1) { if (e == "}") print; found = 1; exit }
		on { print }
		END { exit !found }' "$1" || {
		echo "contract.sh: no part from '$2' to '$3' in $1: update this script" >&2
		exit 1
	}
}

# ── status --json: tests/status.sh's stub gh, test data, setup, status and config, and its pr_state ──
stub=$work/status
mkdir -p "$stub"
{
	part "$root/tests/status.sh" 'cat >"$stub/gh" <<' 'expect() {'
	part "$root/tests/status.sh" 'pr_state() {' '}'
} >"$work/status-stub.sh"
# shellcheck source=/dev/null
source "$work/status-stub.sh"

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
	pr(15; {createdAt: ago(50), title: "Export, again", body: "Replaces #14."})]'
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
touch "$stub/fail.gc"
status --json
sample status-gc-null.json "status --json (gc query failing)"

# ── show --json: tests/show.sh's reviews, threads, compares and stub gh, and its run ──
stub=$work/show
mkdir -p "$stub"
nl=$'\n'
part "$root/tests/show.sh" '# Round 1 is posted' 'expect() {' >"$work/show-stub.sh"
# shellcheck source=/dev/null
source "$work/show-stub.sh"
run show https://h/o/r/pull/1 --json
sample show.json "show --json"
echo '[{"body": "plain human review", "commit_id": "aaaaaaa1", "submitted_at": "2026-01-01T08:00:00Z",
	"user": {"login": "carol"}}]' >"$stub/reviews.json"
echo '{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":{"body":"","reviewThreads":{"nodes":[]}}}}}' \
	>"$stub/graphql.json"
run show https://h/o/r/pull/2 --json
sample show-empty.json "show --json (no rounds)"
echo "$out_dir"
